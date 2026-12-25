//
//  BytePatch.swift
//  Osmium
//
//  Generation-verified hex snapshot reading, search, and fixed-length in-place
//  byte patching adapted from WQ Files (WQHexViewerHelpers.h, WQCore.h/.m,
//  WQHexViewer.m `wqh_open_snapshot`/`wqh_pread`, WQAccess.m `wq_patch_if_unchanged_get_version`).
//

import Darwin
import Foundation

// Darwin's flock function shares a Swift name with struct flock.
@inline(__always)
private func flockDescriptor(_ fd: Int32, _ operation: Int32) -> Int32 {
    flock(fd, operation)
}

public struct BytePatch: BytePatchProtocol, Sendable {
    public static let defaultPageSize = 64 * 1024
    public static let searchChunkSize = 1024 * 1024
    public static let maxSearchInputBytes = 1024 * 1024

    private let ioHooks: POSIXIOHooks

    public init(ioHooks: POSIXIOHooks = .system) {
        self.ioHooks = ioHooks
    }

    // MARK: - Portable Validation Helpers (WQHexViewerHelpers.h & WQCore.m)

    public static func isSearchInputWithinLimit(_ text: String) -> Bool {
        text.utf8.count <= maxSearchInputBytes
    }

    /// Parses a complete trimmed unsigned decimal or `0x`-prefixed hexadecimal offset.
    public static func parseOffset(_ text: String) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isHex = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
        let digits = isHex ? String(trimmed.dropFirst(2)) : trimmed
        guard !digits.isEmpty else { return nil }

        guard let first = digits.unicodeScalars.first, first != "-", first != "+" else {
            return nil
        }
        for scalar in digits.unicodeScalars {
            let v = scalar.value
            let isDecimal = v >= 0x30 && v <= 0x39
            let isHexLetter = (v >= 0x61 && v <= 0x66) || (v >= 0x41 && v <= 0x46)
            if !(isDecimal || (isHex && isHexLetter)) {
                return nil
            }
        }
        return UInt64(digits, radix: isHex ? 16 : 10)
    }

    public static func exactHexInputCharacterLimit(for byteCount: Int) -> Int {
        guard byteCount >= 0 else { return 0 }
        if byteCount > (Int.max - 256) / 4 { return Int.max }
        return byteCount * 4 + 256
    }

    /// Parses ASCII hex digit pairs separated by whitespace (optionally ignoring `<` and `>`).
    public static func parseHex(_ text: String, allowAngleBrackets: Bool = false) -> Data? {
        parseHexBounded(text, allowAngleBrackets: allowAngleBrackets, maxBytes: Int.max)
    }

    /// Parses exactly `count` bytes of hex (no angle brackets), rejecting oversized text upfront.
    public static func parseHexExactly(_ text: String, count: Int) -> Data? {
        guard count >= 0, text.utf16.count <= exactHexInputCharacterLimit(for: count) else {
            return nil
        }
        guard let bytes = parseHexBounded(text, allowAngleBrackets: false, maxBytes: count),
              bytes.count == count
        else {
            return nil
        }
        return bytes
    }

    /// Overflow-safe validation for a fixed-length in-place patch range.
    public static func isPatchRangeValid(offset: UInt64, length: Int, fileSize: UInt64) -> Bool {
        guard length >= 0 else { return false }
        return offset <= fileSize && UInt64(length) <= fileSize - offset
    }

    /// Coalesces sparse byte edits into sorted, non-overlapping contiguous runs.
    public static func coalesceRuns(from edits: [UInt64: UInt8]) -> [BytePatchRun] {
        guard !edits.isEmpty else { return [] }
        let sortedOffsets = edits.keys.sorted()
        var runs: [BytePatchRun] = []
        var runStart: UInt64 = sortedOffsets[0]
        var runBytes = Data()

        for offset in sortedOffsets {
            guard let byte = edits[offset] else { continue }
            if !runBytes.isEmpty && offset == runStart + UInt64(runBytes.count) {
                runBytes.append(byte)
            } else {
                if !runBytes.isEmpty {
                    runs.append(BytePatchRun(offset: runStart, data: runBytes))
                }
                runStart = offset
                runBytes = Data([byte])
            }
        }
        if !runBytes.isEmpty {
            runs.append(BytePatchRun(offset: runStart, data: runBytes))
        }
        return runs
    }

    // MARK: - Generation-Verified Reading & Search (WQHexViewer.m)

    /// Captures a stable regular-file generation stamp confirmed against an open descriptor.
    public func captureGeneration(at url: URL) throws -> FileGenerationStamp {
        var lastError: Error?
        for _ in 0..<3 {
            do {
                let stamp = try POSIXFileIO.captureGeneration(at: url)
                let fd = try POSIXFileIO.openSnapshot(at: url, expectedGeneration: stamp)
                Darwin.close(fd)
                return stamp
            } catch EditorError.generationChanged {
                lastError = EditorError.generationChanged(
                    "The file changed while it was being opened. Open it again."
                )
                continue
            } catch {
                throw error
            }
        }
        throw lastError ?? EditorError.generationChanged(
            "The file changed while it was being opened. Open it again."
        )
    }

    /// Reads up to `length` bytes at `offset` from a generation-verified descriptor.
    /// Re-verifies `fstat(fd)` after reading so concurrent modification never slips through.
    public func readRange(
        at url: URL,
        offset: UInt64,
        length: Int,
        expectedGeneration: FileGenerationStamp
    ) throws -> HexPageData {
        guard length >= 0 else {
            throw EditorError.invalidInput("Read length must be non-negative.")
        }
        guard offset <= expectedGeneration.size else {
            throw EditorError.readPastEnd(offset: offset, fileSize: expectedGeneration.size)
        }
        let want = Int(min(UInt64(length), expectedGeneration.size - offset))
        let fd = try POSIXFileIO.openSnapshot(at: url, expectedGeneration: expectedGeneration)
        defer { Darwin.close(fd) }

        let bytes = try POSIXFileIO.preadRange(
            fd: fd,
            offset: offset,
            length: want,
            requireExactLength: false,
            hooks: ioHooks
        )
        let after = try POSIXFileIO.captureGeneration(fd: fd, pathForError: url.path)
        guard after == expectedGeneration else {
            throw EditorError.generationChanged(
                "The file changed while it was being read. Open it again."
            )
        }
        if bytes.count != want {
            throw EditorError.shortRead(expected: want, actual: bytes.count)
        }
        return HexPageData(offset: offset, bytes: bytes, generation: after)
    }

    /// Forward chunked search across 1 MiB windows with `needle.count - 1` overlap.
    public func search(
        at url: URL,
        needle: Data,
        from startOffset: UInt64,
        expectedGeneration: FileGenerationStamp,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> HexSearchResult {
        guard !needle.isEmpty else {
            throw EditorError.invalidInput("Search needle cannot be empty.")
        }
        guard needle.count <= Self.maxSearchInputBytes else {
            throw EditorError.sizeLimitExceeded(limitBytes: Self.maxSearchInputBytes, actualBytes: needle.count)
        }
        let fileSize = expectedGeneration.size
        guard startOffset < fileSize, UInt64(needle.count) <= fileSize - startOffset else {
            return HexSearchResult(foundOffset: nil, searchedFrom: startOffset, generation: expectedGeneration)
        }

        let fd = try POSIXFileIO.openSnapshot(at: url, expectedGeneration: expectedGeneration)
        defer { Darwin.close(fd) }

        let requestLength = Self.searchChunkSize + needle.count - 1
        var position = startOffset
        var foundOffset: UInt64?

        while position < fileSize && foundOffset == nil {
            if isCancelled?() == true {
                throw EditorError.cancelled
            }
            let remaining = fileSize - position
            let chunkLen = Int(min(UInt64(requestLength), remaining))
            let chunk = try POSIXFileIO.preadRange(
                fd: fd,
                offset: position,
                length: chunkLen,
                requireExactLength: false,
                hooks: ioHooks
            )
            let check = try POSIXFileIO.captureGeneration(fd: fd, pathForError: url.path)
            guard check == expectedGeneration else {
                throw EditorError.generationChanged("The file changed during search. Open it again.")
            }
            if chunk.count < needle.count { break }
            if let range = chunk.range(of: needle) {
                foundOffset = position + UInt64(range.lowerBound)
                break
            }
            if remaining <= UInt64(Self.searchChunkSize) { break }
            position += UInt64(Self.searchChunkSize)
        }

        return HexSearchResult(foundOffset: foundOffset, searchedFrom: startOffset, generation: expectedGeneration)
    }

    // MARK: - Fixed-Length In-Place Patch (wq_patch_if_unchanged_get_version)

    /// Applies fixed-length byte runs in place on the same inode under an exclusive `flock`.
    /// Verifies generation before and after locking, backs up via `journalBridge` (if provided),
    /// flushes with `F_FULLFSYNC`, verifies every patched range by readback, and rolls back
    /// original bytes on failure. Never changes the file size.
    public func applyPatch(
        to url: URL,
        plan: BytePatchPlan,
        context: EditorWriteContext? = nil,
        journalBridge: (any EditorJournalBridge)? = nil
    ) async throws -> BytePatchReceipt {
        guard !plan.runs.isEmpty else {
            throw EditorError.invalidInput("No byte edits to apply.")
        }
        let sortedRuns = plan.runs.sorted { $0.offset < $1.offset }
        for (index, run) in sortedRuns.enumerated() {
            guard !run.data.isEmpty else {
                throw EditorError.invalidInput("Patch run at offset \(run.offset) is empty.")
            }
            guard Self.isPatchRangeValid(offset: run.offset, length: run.data.count, fileSize: plan.expectedGeneration.size) else {
                throw EditorError.outOfRange(
                    offset: run.offset,
                    length: run.data.count,
                    fileSize: plan.expectedGeneration.size
                )
            }
            if index > 0 {
                let prev = sortedRuns[index - 1]
                guard prev.offset + UInt64(prev.data.count) <= run.offset else {
                    throw EditorError.invalidInput("Patch runs overlap at offset \(run.offset).")
                }
            }
        }

        let canonical = POSIXFileIO.canonicalVarURL(url)
        let fd: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(ptr, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        if fd < 0 {
            let err = errno
            if err == ENOENT { throw EditorError.fileNotFound(canonical.path) }
            if err == ELOOP { throw EditorError.notARegularFile(canonical.path) }
            throw EditorError.posixFailure(operation: "open(O_RDWR)", code: err, message: POSIXFileIO.errnoMessage(err))
        }
        defer { Darwin.close(fd) }

        if flockDescriptor(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if err == EWOULDBLOCK || err == EAGAIN {
                throw EditorError.fileLocked(canonical.lastPathComponent)
            }
            throw EditorError.posixFailure(operation: "flock", code: err, message: POSIXFileIO.errnoMessage(err))
        }
        defer { _ = flockDescriptor(fd, LOCK_UN) }

        let lockedGeneration = try POSIXFileIO.captureGeneration(fd: fd, pathForError: canonical.path)
        guard lockedGeneration == plan.expectedGeneration else {
            throw EditorError.generationChanged(
                "The file changed after it was opened. Your edits were not written."
            )
        }

        // Capture original bytes for every patched run so rollback works even on huge files.
        var originalRuns: [BytePatchRun] = []
        originalRuns.reserveCapacity(sortedRuns.count)
        for run in sortedRuns {
            let original = try POSIXFileIO.preadRange(
                fd: fd,
                offset: run.offset,
                length: run.data.count,
                requireExactLength: true,
                hooks: ioHooks
            )
            originalRuns.append(BytePatchRun(offset: run.offset, data: original))
        }

        // Above the whole-file backup cap there is no honest version
        // record to write: recording existed=false for a file that does
        // exist would fake history and break restore. Refuse instead.
        if journalBridge != nil,
           lockedGeneration.size > UInt64(DocumentCodec.maxSerializedBytes) {
            throw EditorError.sizeLimitExceeded(
                limitBytes: DocumentCodec.maxSerializedBytes,
                actualBytes: Int(min(lockedGeneration.size, UInt64(Int.max)))
            )
        }

        let writeContext = context ?? EditorWriteContext.forFileURL(canonical, note: "Hex fixed-length byte patch")
        var prepared: EditorPreparedTransaction?

        if let journalBridge {
            let fullBefore: Data?
            let fullTarget: Data?
            // Record whole-file blobs for files up to 64 MiB; for larger files record patched run payload.
            if lockedGeneration.size <= UInt64(DocumentCodec.maxSerializedBytes) {
                let rawBefore = try POSIXFileIO.preadRange(
                    fd: fd,
                    offset: 0,
                    length: Int(lockedGeneration.size),
                    requireExactLength: true,
                    hooks: ioHooks
                )
                var rawAfter = rawBefore
                for run in sortedRuns {
                    let start = Int(run.offset)
                    rawAfter.replaceSubrange(start..<(start + run.data.count), with: run.data)
                }
                fullBefore = rawBefore
                fullTarget = rawAfter
            } else {
                fullBefore = nil
                fullTarget = nil
            }
            prepared = try await journalBridge.prepareBackupAndJournal(
                context: writeContext,
                primaryBeforeData: fullBefore,
                companionBeforeEntries: [],
                targetData: fullTarget,
                backupDirection: .preWriteBackup
            )
        }

        var enteredMutation = false
        do {
            if let prepared, let journalBridge {
                try await journalBridge.markWriting(transactionID: prepared.transactionID)
            }
            enteredMutation = true

            for run in sortedRuns {
                try POSIXFileIO.pwriteAll(fd: fd, offset: run.offset, data: run.data, hooks: ioHooks)
            }
            try POSIXFileIO.syncDescriptor(fd)

            if let prepared, let journalBridge {
                try await journalBridge.markVerifying(transactionID: prepared.transactionID)
            }

            // Independent readback verification while descriptor stays locked.
            for run in sortedRuns {
                let reread = try POSIXFileIO.preadRange(
                    fd: fd,
                    offset: run.offset,
                    length: run.data.count,
                    requireExactLength: true,
                    hooks: ioHooks
                )
                guard reread == run.data else {
                    throw EditorError.verificationFailed(
                        "Patched bytes at offset 0x\(String(run.offset, radix: 16)) failed readback verification."
                    )
                }
            }

            let savedGeneration = try POSIXFileIO.captureGeneration(fd: fd, pathForError: canonical.path)
            guard savedGeneration.size == lockedGeneration.size,
                  savedGeneration.sameObject(as: lockedGeneration)
            else {
                throw EditorError.verificationFailed("In-place patch violated fixed-length or same-inode invariant.")
            }

            var commitReceipt: EditorCommitReceipt?
            if let prepared, let journalBridge {
                let committedFull: Data?
                if savedGeneration.size <= UInt64(DocumentCodec.maxSerializedBytes) {
                    committedFull = try POSIXFileIO.preadRange(
                        fd: fd,
                        offset: 0,
                        length: Int(savedGeneration.size),
                        requireExactLength: true,
                        hooks: ioHooks
                    )
                } else {
                    committedFull = nil
                }
                commitReceipt = try await journalBridge.completeTransaction(
                    prepared,
                    context: writeContext,
                    committedData: committedFull,
                    companionAfterEntries: [],
                    commitDirection: .postWriteCommit
                )
            }

            let totalBytes = sortedRuns.reduce(0) { $0 + $1.data.count }
            return BytePatchReceipt(
                newGeneration: savedGeneration,
                patchedByteCount: totalBytes,
                appliedRuns: sortedRuns,
                commitReceipt: commitReceipt
            )
        } catch {
            if !enteredMutation {
                if let prepared, let journalBridge {
                    await journalBridge.failTransaction(
                        prepared,
                        errorMessage: error.localizedDescription,
                        needsManualResolution: false
                    )
                }
                throw error
            }

            do {
                for original in originalRuns {
                    try POSIXFileIO.pwriteAll(fd: fd, offset: original.offset, data: original.data, hooks: ioHooks)
                }
                try POSIXFileIO.syncDescriptor(fd)
                for original in originalRuns {
                    let check = try POSIXFileIO.preadRange(
                        fd: fd,
                        offset: original.offset,
                        length: original.data.count,
                        requireExactLength: true,
                        hooks: ioHooks
                    )
                    guard check == original.data else {
                        throw EditorError.verificationFailed("Rollback readback mismatch at offset \(original.offset).")
                    }
                }
                if let prepared, let journalBridge {
                    await journalBridge.failTransaction(
                        prepared,
                        errorMessage: "Rolled back after patch error: \(error.localizedDescription)",
                        needsManualResolution: false
                    )
                }
            } catch let rollbackError {
                if let prepared, let journalBridge {
                    await journalBridge.failTransaction(
                        prepared,
                        errorMessage: "Rollback failed: \(rollbackError.localizedDescription)",
                        needsManualResolution: true
                    )
                }
                throw EditorError.rollbackFailed(
                    original: error.localizedDescription,
                    rollback: rollbackError.localizedDescription
                )
            }
            throw error
        }
    }

    // MARK: - Private Hex Parsing Helper (WQCore.m)

    private static func hexNibble(_ scalar: UnicodeScalar) -> UInt8? {
        let v = scalar.value
        if v >= 0x30 && v <= 0x39 { return UInt8(v - 0x30) }
        if v >= 0x61 && v <= 0x66 { return UInt8(v - 0x61 + 10) }
        if v >= 0x41 && v <= 0x46 { return UInt8(v - 0x41 + 10) }
        return nil
    }

    private static func parseHexBounded(_ text: String, allowAngleBrackets: Bool, maxBytes: Int) -> Data? {
        var out = Data()
        out.reserveCapacity(min(maxBytes, 4096))
        var high: UInt8?
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            if allowAngleBrackets && (scalar == "<" || scalar == ">") { continue }
            guard let nibble = hexNibble(scalar) else { return nil }
            if let h = high {
                out.append((h << 4) | nibble)
                high = nil
            } else {
                if out.count >= maxBytes { return nil }
                high = nibble
            }
        }
        return high == nil ? out : nil
    }
}

// MARK: - SwiftUI-Callable Actor Session for Hex Viewing & Editing

public actor HexDocumentSession {
    public let url: URL
    private let patcher: BytePatch
    private let pageSize: Int
    private var generation: FileGenerationStamp
    private var pages: [UInt64: Data] = [:]
    private var stagedEdits: [UInt64: UInt8] = [:]
    private var revision: Int = 0

    public init(url: URL, patcher: BytePatch = BytePatch(), pageSize: Int = BytePatch.defaultPageSize) throws {
        self.url = url
        self.patcher = patcher
        self.pageSize = max(1, pageSize)
        self.generation = try patcher.captureGeneration(at: url)
    }

    public func currentGeneration() -> FileGenerationStamp {
        generation
    }

    public func fileSize() -> UInt64 {
        generation.size
    }

    public func pendingEditCount() -> Int {
        stagedEdits.count
    }

    public func isDirty() -> Bool {
        !stagedEdits.isEmpty
    }

    public func readPage(index pageIndex: UInt64) throws -> Data {
        if let cached = pages[pageIndex] {
            return cached
        }
        let offset = pageIndex * UInt64(pageSize)
        let page = try patcher.readRange(at: url, offset: offset, length: pageSize, expectedGeneration: generation)
        if pages.count >= 64 {
            pages.removeAll(keepingCapacity: true)
        }
        pages[pageIndex] = page.bytes
        return page.bytes
    }

    public func effectiveByte(at offset: UInt64) throws -> UInt8 {
        if let edited = stagedEdits[offset] {
            return edited
        }
        return try originalByte(at: offset)
    }

    public func originalByte(at offset: UInt64) throws -> UInt8 {
        guard offset < generation.size else {
            throw EditorError.readPastEnd(offset: offset, fileSize: generation.size)
        }
        let pageIndex = offset / UInt64(pageSize)
        let pageData = try readPage(index: pageIndex)
        let localIndex = Int(offset % UInt64(pageSize))
        guard localIndex < pageData.count else {
            throw EditorError.shortRead(expected: localIndex + 1, actual: pageData.count)
        }
        return pageData[pageData.startIndex + localIndex]
    }

    public func stageByteOverwrite(at offset: UInt64, hexInput: String, byteCount: Int) throws {
        guard BytePatch.isPatchRangeValid(offset: offset, length: byteCount, fileSize: generation.size) else {
            throw EditorError.outOfRange(offset: offset, length: byteCount, fileSize: generation.size)
        }
        guard let parsed = BytePatch.parseHexExactly(hexInput, count: byteCount) else {
            throw EditorError.invalidInput("Enter exactly \(byteCount) bytes in hexadecimal.")
        }
        for i in 0..<byteCount {
            let targetOffset = offset + UInt64(i)
            let newByte = parsed[parsed.startIndex + i]
            let original = try originalByte(at: targetOffset)
            if original == newByte {
                stagedEdits.removeValue(forKey: targetOffset)
            } else {
                stagedEdits[targetOffset] = newByte
            }
        }
        revision += 1
    }

    public func discardEdits() {
        stagedEdits.removeAll()
        revision += 1
    }

    public func buildPatchPlan() -> BytePatchPlan {
        let runs = BytePatch.coalesceRuns(from: stagedEdits)
        return BytePatchPlan(
            expectedGeneration: generation,
            runs: runs,
            totalChangedBytes: stagedEdits.count
        )
    }

    /// Byte offsets with a staged (uncommitted) overwrite, in ascending order.
    public func pendingEditOffsets() -> [UInt64] {
        stagedEdits.keys.sorted()
    }

    /// Reads `[offset, offset+length)` once and returns both the effective (staged) bytes
    /// and the on-disk originals, so a viewer page never has to issue per-byte calls.
    /// The read is generation-verified and may span page boundaries.
    public func readWindow(offset: UInt64, length: Int) throws -> (effective: [UInt8], original: [UInt8]) {
        guard length >= 0 else {
            throw EditorError.invalidInput("Window length must be non-negative.")
        }
        guard offset <= generation.size, UInt64(length) <= generation.size - offset else {
            throw EditorError.outOfRange(offset: offset, length: length, fileSize: generation.size)
        }
        guard length > 0 else { return ([], []) }
        let page = try patcher.readRange(at: url, offset: offset, length: length, expectedGeneration: generation)
        let original = [UInt8](page.bytes)
        var effective = original
        for delta in 0..<original.count {
            let absolute = offset + UInt64(delta)
            if let staged = stagedEdits[absolute] {
                effective[delta] = staged
            }
        }
        return (effective, original)
    }

    public func search(
        needle: Data,
        from offset: UInt64,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> HexSearchResult {
        try patcher.search(
            at: url,
            needle: needle,
            from: offset,
            expectedGeneration: generation,
            isCancelled: isCancelled
        )
    }

    public func save(
        context: EditorWriteContext? = nil,
        journalBridge: (any EditorJournalBridge)? = nil
    ) async throws -> BytePatchReceipt {
        let savedRevision = revision
        let plan = buildPatchPlan()
        do {
            let receipt = try await patcher.applyPatch(
                to: url,
                plan: plan,
                context: context,
                journalBridge: journalBridge
            )
            generation = receipt.newGeneration
            pages.removeAll()
            if revision == savedRevision {
                stagedEdits.removeAll()
            }
            return receipt
        } catch {
            // A failed patch leaves the file rolled back and the plan stale, so the cached
            // pages are dropped and the still-staged edits stay available for retry.
            pages.removeAll()
            throw error
        }
    }
}
