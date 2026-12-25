//
//  DatabaseSession.swift
//  Osmium
//
//  SQLite WAL file-family snapshot, read-only/edit session, CSV export,
//  transactional sqlite3_backup save, and sidecar-safe restore adapted from
//  WQ Files (WQSQLiteViewer.m, WQSQLiteSave.h/.m, WQSQLiteSupport.h, WQAccess.m).
//

import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteCancelBox {
    let isCancelled: @Sendable () -> Bool
    init(_ isCancelled: @escaping @Sendable () -> Bool) {
        self.isCancelled = isCancelled
    }
}

private func sqliteProgressCallback(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context else { return 0 }
    let box = Unmanaged<SQLiteCancelBox>.fromOpaque(context).takeUnretainedValue()
    return box.isCancelled() ? 1 : 0
}

// MARK: - SQLite Formatting & File-Family Helpers (WQSQLiteSupport.h & WQSQLiteSave.m)

public enum SQLiteFamilyManager {
    public static let previewByteCap = 1024
    public static let detailByteCap = 256 * 1024
    public static let wholeValueByteCap = 8 * 1024 * 1024
    public static let restoreSuffixes = ["-wal", "-journal", "-shm"]

    public static func sidecarURL(for baseURL: URL, suffix: String) -> URL {
        URL(fileURLWithPath: baseURL.path + suffix)
    }

    public static func isSQLiteHeader(_ data: Data) -> Bool {
        let magic = Array("SQLite format 3\0".utf8)
        guard data.count >= magic.count else { return false }
        return data.prefix(magic.count).elementsEqual(magic)
    }

    public static func isSQLiteDatabaseFile(at url: URL) -> Bool {
        guard let fd = try? POSIXFileIO.openRegularForReading(at: url) else { return false }
        defer { Darwin.close(fd) }
        guard let head = try? POSIXFileIO.preadRange(fd: fd, offset: 0, length: 16, requireExactLength: true) else {
            return false
        }
        return isSQLiteHeader(head)
    }

    /// Captures generation stamps for the main database and optional regular `-wal` file.
    public static func sourceState(at url: URL) -> SQLiteSourceState? {
        guard let main = try? POSIXFileIO.captureGeneration(at: url) else { return nil }
        let walURL = sidecarURL(for: url, suffix: "-wal")
        let wal = try? POSIXFileIO.captureGeneration(at: walURL)
        return SQLiteSourceState(main: main, wal: wal)
    }

    /// Matches `wq_sqlite_companion_holds_changes`:
    /// - Empty files hold no changes.
    /// - Non-empty `-wal` holds changes.
    /// - Non-empty `-journal` with all-zero first 8 bytes (`journal_mode=PERSIST` idle journal) holds no changes.
    public static func companionHoldsChanges(at url: URL) -> Bool {
        guard let stamp = try? POSIXFileIO.captureGeneration(at: url), stamp.size > 0 else {
            return false
        }
        if !url.lastPathComponent.hasSuffix("-journal") {
            return true
        }
        guard let fd = try? POSIXFileIO.openRegularForReading(at: url) else {
            return true
        }
        defer { Darwin.close(fd) }
        guard let magic = try? POSIXFileIO.preadRange(fd: fd, offset: 0, length: 8, requireExactLength: true) else {
            return true
        }
        return magic.contains { $0 != 0 }
    }

    /// Whether a backup file should be restored as a SQLite file family (plain header
    /// OR a non-empty `-wal`/`-journal` backed up beside it, covering encrypted databases).
    public static func backupIsDatabaseSet(at backupMainURL: URL) -> Bool {
        if isSQLiteDatabaseFile(at: backupMainURL) { return true }
        for suffix in ["-wal", "-journal"] {
            let side = sidecarURL(for: backupMainURL, suffix: suffix)
            if let stamp = try? POSIXFileIO.captureGeneration(at: side), stamp.size > 0 {
                return true
            }
        }
        return false
    }

    /// Pre-checks that live sidecars are regular files (never symlinks or directories)
    /// before mutating the target database during restore.
    public static func validateRestoreSidecarsPossible(originalURL: URL, backupMainURL: URL) throws {
        guard backupIsDatabaseSet(at: backupMainURL) else { return }
        for suffix in restoreSuffixes {
            let live = sidecarURL(for: originalURL, suffix: suffix)
            var st = stat()
            let rc: Int32 = live.withUnsafeFileSystemRepresentation { ptr in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &st)
            }
            if rc == 0 && !POSIXFileIO.isRegularFile(st) {
                throw EditorError.notARegularFile(
                    "\(live.lastPathComponent) is not a regular file, so the restored database could open with stale data."
                )
            }
        }
    }

    /// Creates a self-contained logical copy of `mainURL` with optional `walURL`
    /// checkpointed (`TRUNCATE`) and integrity-checked (`quick_check`), leaving no sidecars.
    public static func createLogicalBackupCopy(
        mainURL: URL,
        walURL: URL?,
        destinationURL: URL
    ) throws {
        let fm = FileManager()
        let destWAL = sidecarURL(for: destinationURL, suffix: "-wal")
        let destSHM = sidecarURL(for: destinationURL, suffix: "-shm")
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        for path in [destinationURL, destWAL, destSHM] {
            try? fm.removeItem(at: path)
        }
        try fm.copyItem(at: mainURL, to: destinationURL)
        if let walURL {
            try fm.copyItem(at: walURL, to: destWAL)
        }

        var db: OpaquePointer?
        let openRC = destinationURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return SQLITE_CANTOPEN }
            return sqlite3_open_v2(ptr, &db, SQLITE_OPEN_READWRITE, nil)
        }
        guard openRC == SQLITE_OK, let db else {
            let msg = db.map(sqliteErrorMessage) ?? "Failed to open logical backup copy."
            if let db { sqlite3_close(db) }
            throw EditorError.sqliteError(code: openRC, message: msg)
        }

        var ok = true
        var failureMessage: String?

        if walURL != nil {
            let ckpt = runPragmaInts(db: db, sql: "PRAGMA wal_checkpoint(TRUNCATE)", count: 3)
            if ckpt == nil || ckpt?[0] != 0 {
                ok = false
                failureMessage = "WAL checkpoint failed: \(sqliteErrorMessage(db))"
            }
        }
        if ok, let problem = quickCheck(db: db) {
            ok = false
            failureMessage = problem
        }

        let closeRC = sqlite3_close(db)
        if closeRC != SQLITE_OK && ok {
            ok = false
            failureMessage = "sqlite3_close failed (\(closeRC))"
        }

        if ok, walURL != nil,
           let walStamp = try? POSIXFileIO.captureGeneration(at: destWAL),
           walStamp.size > 0 {
            ok = false
            failureMessage = "Checkpoint did not empty -wal."
        }

        try? fm.removeItem(at: destWAL)
        try? fm.removeItem(at: destSHM)

        if !ok {
            try? fm.removeItem(at: destinationURL)
            throw EditorError.sqliteIntegrityFailed(failureMessage ?? "Logical backup creation failed.")
        }
    }

    /// Restores a backed-up database (and handles `-wal`, `-journal`, `-shm` companions)
    /// over `originalURL`, matching `wq_restore_file_set` and `wq_sqlite_restore_sidecars`.
    /// On any sidecar error after main is replaced, rolls back both sidecars and main.
    public static func restoreFileFamily(
        originalURL: URL,
        backupMainURL: URL,
        mayReplace: Bool = true,
        archiveDirectoryURL: URL? = nil,
        context: EditorWriteContext? = nil,
        journalBridge: (any EditorJournalBridge)? = nil
    ) async throws -> SQLiteFamilyRestoreReceipt {
        let canonical = POSIXFileIO.canonicalVarURL(originalURL)
        try validateRestoreSidecarsPossible(originalURL: canonical, backupMainURL: backupMainURL)

        let fm = FileManager()
        let existed = fm.fileExists(atPath: canonical.path)
        if existed && !mayReplace {
            throw EditorError.invalidInput("Target file already exists and mayReplace is false: \(canonical.lastPathComponent)")
        }

        let archiveDir: URL
        if let archiveDirectoryURL {
            archiveDir = archiveDirectoryURL
            try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        } else {
            archiveDir = fm.temporaryDirectory.appendingPathComponent("osmium-sqlite-restore-archive-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        }

        let originalMainData = existed ? try Data(contentsOf: canonical, options: .uncached) : nil
        let backupMainData = try Data(contentsOf: backupMainURL, options: .uncached)
        var beforeCompanions: [EditorBackupEntry] = []
        for suffix in restoreSuffixes {
            let live = sidecarURL(for: canonical, suffix: suffix)
            if let data = try? Data(contentsOf: live, options: .uncached) {
                beforeCompanions.append(EditorBackupEntry(relativePath: live.lastPathComponent, existed: true, data: data))
            }
        }

        let writeContext = context ?? EditorWriteContext.forFileURL(canonical, note: "Restore SQLite database family")
        var prepared: EditorPreparedTransaction?
        if let journalBridge {
            prepared = try await journalBridge.prepareBackupAndJournal(
                context: writeContext,
                primaryBeforeData: originalMainData,
                companionBeforeEntries: beforeCompanions,
                targetData: backupMainData,
                backupDirection: .preRestoreBackup
            )
        }

        // Keep an on-disk copy of pre-restore main for rollback if sidecar handling fails.
        let mainArchiveURL = archiveDir.appendingPathComponent(canonical.lastPathComponent)
        if existed {
            try? fm.removeItem(at: mainArchiveURL)
            try fm.copyItem(at: canonical, to: mainArchiveURL)
        }

        var archivedSidecars: [(live: URL, archived: URL)] = []
        var createdSidecars: [URL] = []
        var resetSidecarNames: [String] = []
        var mainReplaced = false

        do {
            if let prepared, let journalBridge {
                try await journalBridge.markWriting(transactionID: prepared.transactionID)
            }
            try fm.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeDataReplacingFile(backupMainData, to: canonical)
            mainReplaced = true

            if backupIsDatabaseSet(at: backupMainURL) {
                for suffix in restoreSuffixes {
                    let holdsRows = suffix != "-shm"
                    let live = sidecarURL(for: canonical, suffix: suffix)
                    let savedSide = sidecarURL(for: backupMainURL, suffix: suffix)
                    let savedSideStamp = try? POSIXFileIO.captureGeneration(at: savedSide)
                    let savedHasRows = holdsRows && (savedSideStamp?.size ?? 0) > 0

                    var liveSt = stat()
                    let liveExists = live.withUnsafeFileSystemRepresentation { ptr -> Bool in
                        guard let ptr else { return false }
                        return Darwin.lstat(ptr, &liveSt) == 0
                    }

                    if !liveExists {
                        if savedHasRows {
                            let sideData = try Data(contentsOf: savedSide, options: .uncached)
                            try writeDataReplacingFile(sideData, to: live)
                            createdSidecars.append(live)
                            resetSidecarNames.append(live.lastPathComponent)
                        }
                        continue
                    }

                    guard POSIXFileIO.isRegularFile(liveSt) else {
                        throw EditorError.notARegularFile("\(live.lastPathComponent) is not a regular file.")
                    }

                    if liveSt.st_size == 0 && !savedHasRows {
                        continue
                    }

                    // Archive the live sidecar before modifying it.
                    let archivedSideURL = archiveDir.appendingPathComponent(live.lastPathComponent)
                    try? fm.removeItem(at: archivedSideURL)
                    try fm.copyItem(at: live, to: archivedSideURL)
                    archivedSidecars.append((live: live, archived: archivedSideURL))

                    if holdsRows, let savedSideStamp, savedSideStamp.size > 0 {
                        let sideData = try Data(contentsOf: savedSide, options: .uncached)
                        try writeDataReplacingFile(sideData, to: live)
                    } else {
                        // Empty the live sidecar so newer WAL/journal/SHM frames cannot overlay the restored DB.
                        try writeDataReplacingFile(Data(), to: live)
                    }
                    resetSidecarNames.append(live.lastPathComponent)
                }
            }

            if let prepared, let journalBridge {
                try await journalBridge.markVerifying(transactionID: prepared.transactionID)
            }

            var afterCompanions: [EditorBackupEntry] = []
            for suffix in restoreSuffixes {
                let live = sidecarURL(for: canonical, suffix: suffix)
                if let data = try? Data(contentsOf: live, options: .uncached) {
                    afterCompanions.append(EditorBackupEntry(relativePath: live.lastPathComponent, existed: true, data: data))
                }
            }

            var commitReceipt: EditorCommitReceipt?
            if let prepared, let journalBridge {
                let rereadMain = try Data(contentsOf: canonical, options: .uncached)
                commitReceipt = try await journalBridge.completeTransaction(
                    prepared,
                    context: writeContext,
                    committedData: rereadMain,
                    companionAfterEntries: afterCompanions,
                    commitDirection: .restoreCommit
                )
            }

            return SQLiteFamilyRestoreReceipt(
                restoredMainURL: canonical,
                resetSidecars: resetSidecarNames,
                archivedLiveSidecars: archivedSidecars.map(\.archived),
                commitReceipt: commitReceipt
            )
        } catch {
            // Roll back any created/modified sidecars and main file.
            for created in createdSidecars {
                try? fm.removeItem(at: created)
            }
            for item in archivedSidecars {
                if let prev = try? Data(contentsOf: item.archived, options: .uncached) {
                    try? writeDataReplacingFile(prev, to: item.live)
                }
            }
            if mainReplaced {
                if existed, let prevMain = try? Data(contentsOf: mainArchiveURL, options: .uncached) {
                    try? writeDataReplacingFile(prevMain, to: canonical)
                } else if !existed {
                    try? fm.removeItem(at: canonical)
                }
            }
            if let prepared, let journalBridge {
                await journalBridge.failTransaction(
                    prepared,
                    errorMessage: error.localizedDescription,
                    needsManualResolution: false
                )
            }
            throw error
        }
    }

    // MARK: - Internal SQLite Helpers

    static func sqliteString(_ cString: UnsafePointer<CChar>?) -> String {
        guard let cString else { return "?" }
        if let utf8 = String(validatingUTF8: cString) {
            return utf8
        }
        return String(cString: cString, encoding: .isoLatin1) ?? "?"
    }

    static func sqliteErrorMessage(_ db: OpaquePointer?) -> String {
        guard let db else { return "Unknown SQLite error" }
        return sqliteString(sqlite3_errmsg(db))
    }

    static func quoteIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// Returns exact UTF-8 text without NUL bytes that round-trips byte-for-byte, or `nil`.
    public static func exactText(bytes: UnsafePointer<UInt8>?, length: Int) -> String? {
        if length <= 0 { return "" }
        guard let bytes else { return nil }
        if memchr(bytes, 0, length) != nil { return nil }
        let raw = Data(bytes: bytes, count: length)
        guard let decoded = String(data: raw, encoding: .utf8),
              let reencoded = decoded.data(using: .utf8),
              reencoded == raw
        else {
            return nil
        }
        return decoded
    }

    /// Exact 64-bit signed integer parser (no clamping).
    public static func parseExactInteger(_ text: String) -> Int64? {
        guard !text.isEmpty else { return nil }
        let scalars = Array(text.unicodeScalars)
        var idx = 0
        if scalars[0] == "-" || scalars[0] == "+" {
            idx = 1
        }
        guard idx < scalars.count else { return nil }
        for i in idx..<scalars.count {
            let v = scalars[i].value
            guard v >= 0x30 && v <= 0x39 else { return nil }
        }
        return Int64(text)
    }

    /// Shortest `%g` formatting of a `Double` that round-trips via `strtod`.
    public static func formatReal(_ value: Double) -> String {
        for digits in 15...17 {
            let candidate = String(format: "%.*g", digits, value)
            if strtod(candidate, nil) == value {
                return candidate
            }
        }
        return String(format: "%.17g", value)
    }

    static func formatHexPreview(_ bytes: UnsafePointer<UInt8>?, length: Int, limit: Int) -> String {
        guard let bytes, length > 0 else { return "" }
        let count = min(length, limit)
        var hex = ""
        hex.reserveCapacity(count * 3)
        let digits: [Character] = Array("0123456789abcdef")
        for i in 0..<count {
            let byte = bytes[i]
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0F)])
            if i % 4 == 3 {
                hex.append(" ")
            }
        }
        if length > limit {
            hex += "…"
        }
        return hex
    }

    static func readCellValue(stmt: OpaquePointer, column: Int32, full: Bool, textCap: Int) -> SQLiteCellValue {
        let colType = sqlite3_column_type(stmt, column)
        switch colType {
        case SQLITE_NULL:
            return SQLiteCellValue(kind: .null, displayText: "NULL")
        case SQLITE_INTEGER:
            let val = sqlite3_column_int64(stmt, column)
            return SQLiteCellValue(kind: .integer, displayText: "\(val)", totalByteCount: 8)
        case SQLITE_FLOAT:
            let val = sqlite3_column_double(stmt, column)
            return SQLiteCellValue(kind: .float, displayText: formatReal(val), totalByteCount: 8)
        case SQLITE_BLOB:
            let length = Int(sqlite3_column_bytes(stmt, column))
            let ptr = sqlite3_column_blob(stmt, column)?.assumingMemoryBound(to: UInt8.self)
            let isBplist = length >= 8 && ptr != nil && memcmp(ptr!, "bplist0", 7) == 0
            let previewData: Data? = (ptr != nil && length > 0)
                ? Data(bytes: ptr!, count: min(length, full ? 4096 : 64))
                : Data()
            let display: String
            if isBplist {
                display = "<binary plist, \(length) bytes>"
            } else {
                let hex = formatHexPreview(ptr, length: length, limit: full ? 512 : 16)
                display = "<\(length) bytes> \(hex)"
            }
            return SQLiteCellValue(
                kind: .blob,
                displayText: display,
                blobBytes: previewData,
                isBinaryPlist: isBplist,
                totalByteCount: length
            )
        default:
            let whole = Int(sqlite3_column_bytes(stmt, column))
            let ptr = sqlite3_column_text(stmt, column)
            let isCut = textCap > 0 && whole > textCap
            var length = whole
            if isCut, let ptr {
                length = textCap
                while length > 0 && (ptr[length] & 0xC0) == 0x80 {
                    length -= 1
                }
            }
            let exact = exactText(bytes: ptr, length: length)
            if isCut {
                let display: String
                if let exact {
                    display = full ? exact + "…" : String(exact.prefix(200)) + "…"
                } else if let ptr, length > 0,
                          let decoded = String(data: Data(bytes: ptr, count: length), encoding: .utf8) {
                    let safe = decoded.replacingOccurrences(of: "\0", with: "␀")
                    display = full ? safe + "…" : String(safe.prefix(200)) + "…"
                } else {
                    display = "<text not UTF-8> " + formatHexPreview(ptr, length: length, limit: full ? 512 : 16)
                }
                return SQLiteCellValue(
                    kind: .textTruncated,
                    displayText: display,
                    totalByteCount: whole
                )
            }
            guard let exact else {
                let rawData = (ptr != nil && length > 0) ? Data(bytes: ptr!, count: length) : Data()
                let display: String
                if let decoded = String(data: rawData, encoding: .utf8) {
                    let safe = decoded.replacingOccurrences(of: "\0", with: "␀")
                    display = (!full && safe.count > 200) ? String(safe.prefix(200)) + "…" : safe
                } else {
                    display = "<text not UTF-8> " + formatHexPreview(ptr, length: length, limit: full ? 512 : 16)
                }
                return SQLiteCellValue(
                    kind: .textRaw,
                    displayText: display,
                    rawTextBytes: rawData,
                    totalByteCount: whole
                )
            }
            let shown = (!full && exact.count > 200) ? String(exact.prefix(200)) + "…" : exact
            return SQLiteCellValue(kind: .text, displayText: shown, totalByteCount: whole)
        }
    }

    static func runPragmaInts(db: OpaquePointer, sql: String, count: Int) -> [Int64]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (0..<count).map { sqlite3_column_int64(stmt, Int32($0)) }
    }

    static func quickCheck(db: OpaquePointer) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return sqliteErrorMessage(db)
        }
        defer { sqlite3_finalize(stmt) }
        let result: String
        if sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 0) {
                result = sqliteString(UnsafeRawPointer(text).assumingMemoryBound(to: CChar.self))
            } else {
                result = "?"
            }
        } else {
            result = sqliteErrorMessage(db)
        }
        return result == "ok" ? nil : result
    }

    static func installCopy(_ sourceDB: OpaquePointer, into originalURL: URL) throws {
        let canonical = POSIXFileIO.canonicalVarURL(originalURL)
        var destDB: OpaquePointer?
        let openRC = canonical.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return SQLITE_CANTOPEN }
            return sqlite3_open_v2(ptr, &destDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        }
        defer {
            if let destDB { sqlite3_close(destDB) }
        }
        guard openRC == SQLITE_OK, let destDB else {
            let msg = destDB.map(sqliteErrorMessage) ?? sqliteString(sqlite3_errstr(openRC))
            throw EditorError.sqliteError(code: openRC, message: msg)
        }

        var rc = sqlite3_exec(destDB, "PRAGMA synchronous=FULL", nil, nil, nil)
        if rc == SQLITE_OK {
            guard let backup = sqlite3_backup_init(destDB, "main", sourceDB, "main") else {
                let code = sqlite3_errcode(destDB)
                throw EditorError.sqliteError(code: code, message: sqliteErrorMessage(destDB))
            }
            repeat {
                rc = sqlite3_backup_step(backup, 64)
            } while rc == SQLITE_OK
            let finishRC = sqlite3_backup_finish(backup)
            if rc == SQLITE_DONE {
                rc = finishRC
            }
        }
        guard rc == SQLITE_OK else {
            throw EditorError.sqliteError(code: rc, message: sqliteErrorMessage(destDB))
        }
        // Fold any destination WAL back into the main file explicitly, so
        // the installed database is self-contained and a later read-only
        // verification (which may not be able to create -shm) sees the
        // same content. If another connection keeps the checkpoint busy,
        // the read-only verification that follows is the arbiter: it
        // either sees the WAL content and passes, or fails and the save
        // rolls back. Throwing here would misreport a written database
        // as a plain failure.
        _ = runPragmaInts(db: destDB, sql: "PRAGMA wal_checkpoint(TRUNCATE)", count: 3)
    }

    /// Verifies the installed database through a fresh read-only
    /// connection: quick_check plus a logical comparison (schema and
    /// per-table row sets) against the edited copy. Reading the copy
    /// back instead would only prove the copy is self-consistent.
    static func verifyInstalled(
        installedURL: URL,
        againstCopyURL copyURL: URL
    ) throws {
        let canonical = POSIXFileIO.canonicalVarURL(installedURL)
        var db: OpaquePointer?
        let openRC = canonical.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return SQLITE_CANTOPEN }
            return sqlite3_open_v2(
                ptr,
                &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,
                nil
            )
        }
        guard openRC == SQLITE_OK, let db else {
            let msg = db.map(sqliteErrorMessage) ?? sqliteString(sqlite3_errstr(openRC))
            if let db { sqlite3_close(db) }
            throw EditorError.verificationFailed(
                "Could not open installed database read-only for verification: \(msg)"
            )
        }
        defer { sqlite3_close(db) }

        if let problem = quickCheck(db: db) {
            throw EditorError.sqliteIntegrityFailed(
                "Installed database failed SQLite quick_check: \(problem)"
            )
        }

        let copyURI = URL(fileURLWithPath: copyURL.path).absoluteString + "?mode=ro"
        let quoted = "'" + copyURI.replacingOccurrences(of: "'", with: "''") + "'"
        guard sqlite3_exec(db, "ATTACH DATABASE \(quoted) AS osmium_copy", nil, nil, nil) == SQLITE_OK else {
            throw EditorError.verificationFailed(
                "Could not attach edited copy for comparison: \(sqliteErrorMessage(db))"
            )
        }
        defer { sqlite3_exec(db, "DETACH DATABASE osmium_copy", nil, nil, nil) }

        func differenceCount(_ sql: String) throws -> Int64 {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw EditorError.verificationFailed(
                    "Installed database comparison failed: \(sqliteErrorMessage(db))"
                )
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw EditorError.verificationFailed(
                    "Installed database comparison failed: \(sqliteErrorMessage(db))"
                )
            }
            return sqlite3_column_int64(stmt, 0)
        }

        let schemaDiff = try differenceCount(
            """
            SELECT
              (SELECT COUNT(*) FROM (
                 SELECT type, name, tbl_name, sql FROM main.sqlite_master
                 EXCEPT
                 SELECT type, name, tbl_name, sql FROM osmium_copy.sqlite_master))
              +
              (SELECT COUNT(*) FROM (
                 SELECT type, name, tbl_name, sql FROM osmium_copy.sqlite_master
                 EXCEPT
                 SELECT type, name, tbl_name, sql FROM main.sqlite_master))
            """
        )
        guard schemaDiff == 0 else {
            throw EditorError.verificationFailed(
                "Installed database schema does not match the edited copy."
            )
        }

        var tables: [String] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT name FROM main.sqlite_master WHERE type = 'table' ORDER BY name",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else {
            throw EditorError.verificationFailed(
                "Could not list installed tables: \(sqliteErrorMessage(db))"
            )
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 0) {
                tables.append(sqliteString(UnsafeRawPointer(text).assumingMemoryBound(to: CChar.self)))
            }
        }
        sqlite3_finalize(stmt)

        for table in tables {
            let quotedTable = quoteIdentifier(table)
            let diff = try differenceCount(
                """
                SELECT
                  (SELECT COUNT(*) FROM (
                     SELECT * FROM main.\(quotedTable)
                     EXCEPT
                     SELECT * FROM osmium_copy.\(quotedTable)))
                  +
                  (SELECT COUNT(*) FROM (
                     SELECT * FROM osmium_copy.\(quotedTable)
                     EXCEPT
                     SELECT * FROM main.\(quotedTable)))
                """
            )
            guard diff == 0 else {
                throw EditorError.verificationFailed(
                    "Installed table \(table) does not match the edited copy."
                )
            }
        }
    }

    private static func writeDataReplacingFile(_ data: Data, to targetURL: URL) throws {
        let fm = FileManager()
        let parent = targetURL.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".osmium-sqlite-stage-\(UUID().uuidString).tmp")
        do {
            guard fm.createFile(atPath: stage.path, contents: nil) else {
                throw EditorError.posixFailure(operation: "createFile", code: errno, message: POSIXFileIO.errnoMessage(errno))
            }
            let handle = try FileHandle(forWritingTo: stage)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try POSIXFileIO.syncDescriptor(handle.fileDescriptor)
            let rc: Int32 = stage.withUnsafeFileSystemRepresentation { src in
                targetURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return -1 }
                    return Darwin.rename(src, dst)
                }
            }
            guard rc == 0 else {
                throw EditorError.posixFailure(operation: "rename", code: errno, message: POSIXFileIO.errnoMessage(errno))
            }
            POSIXFileIO.syncDirectory(at: parent)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }
}

// MARK: - DatabaseSession Actor (WQSQLiteSnapshot + Editor)

/// Owns SQLite teardown outside actor isolation so nonisolated deinit never touches actor state.
private final class SQLiteConnectionBox {
    let handle: OpaquePointer
    private let directoryURL: URL
    private var isClosed = false

    init(handle: OpaquePointer, directoryURL: URL) {
        self.handle = handle
        self.directoryURL = directoryURL
    }

    deinit {
        closeOnce()
    }

    func closeOnce() {
        guard !isClosed else { return }
        isClosed = true
        sqlite3_close(handle)
        try? FileManager().removeItem(at: directoryURL)
    }
}

public actor DatabaseSession: DatabaseSessionProtocol {
    public let sourceURL: URL
    public let copiedWAL: Bool

    private let copyURL: URL
    private var connection: SQLiteConnectionBox?
    private var closeRequested = false
    private var activeSaveCount = 0
    private var sourceState: SQLiteSourceState?
    private var editingEnabled: Bool = false
    private var dirty: Bool = false
    private var generation: Int = 0

    public init(sourceURL: URL) throws {
        let canonical = POSIXFileIO.canonicalVarURL(sourceURL)
        self.sourceURL = canonical

        let fm = FileManager()
        let tempDir = fm.temporaryDirectory.appendingPathComponent(
            "osmium-sqlite-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let copyFile = tempDir.appendingPathComponent("db.sqlite")
        self.copyURL = copyFile

        do {
            let stateBefore = SQLiteFamilyManager.sourceState(at: canonical)
            try Self.streamCopy(from: canonical, to: copyFile)

            let walURL = SQLiteFamilyManager.sidecarURL(for: canonical, suffix: "-wal")
            var didCopyWAL = false
            if let walStamp = try? POSIXFileIO.captureGeneration(at: walURL), walStamp.size > 0 {
                let copyWAL = SQLiteFamilyManager.sidecarURL(for: copyFile, suffix: "-wal")
                try Self.streamCopy(from: walURL, to: copyWAL)
                didCopyWAL = true
            }
            self.copiedWAL = didCopyWAL

            let stateAfter = SQLiteFamilyManager.sourceState(at: canonical)
            if let stateBefore, stateBefore == stateAfter {
                self.sourceState = stateBefore
            } else {
                // Viewable copy, but saving is refused because source changed during copy.
                self.sourceState = nil
            }

            var handle: OpaquePointer?
            let openRC = copyFile.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return SQLITE_CANTOPEN }
                return sqlite3_open_v2(ptr, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
            }
            guard openRC == SQLITE_OK, let handle else {
                let msg = handle.map(SQLiteFamilyManager.sqliteErrorMessage) ?? "Cannot open SQLite database."
                if let handle { sqlite3_close(handle) }
                throw EditorError.sqliteError(code: openRC, message: msg)
            }

            sqlite3_exec(handle, "PRAGMA query_only = ON", nil, nil, nil)

            var probe: OpaquePointer?
            var probeRC = sqlite3_prepare_v2(handle, "SELECT count(*) FROM sqlite_master", -1, &probe, nil)
            if probeRC == SQLITE_OK, let probe {
                probeRC = sqlite3_step(probe)
            }
            sqlite3_finalize(probe)
            guard probeRC == SQLITE_ROW else {
                let msg = SQLiteFamilyManager.sqliteErrorMessage(handle)
                sqlite3_close(handle)
                throw EditorError.sqliteError(code: probeRC, message: msg)
            }

            self.connection = SQLiteConnectionBox(handle: handle, directoryURL: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    public func currentSourceState() -> SQLiteSourceState? { sourceState }
    public func isEditingEnabled() -> Bool { editingEnabled }
    public func isDirty() -> Bool { dirty }
    public func revisionGeneration() -> Int { generation }

    /// Defers teardown until an in-flight save releases the connection.
    public func close() {
        closeRequested = true
        releaseConnectionIfIdle()
    }

    private func releaseConnectionIfIdle() {
        guard closeRequested, activeSaveCount == 0, let connection else { return }
        self.connection = nil
        connection.closeOnce()
    }

    public func setEditingEnabled(_ enabled: Bool) throws {
        let handle = try requireOpenDB()
        if enabled && sourceState == nil {
            throw EditorError.sqliteSourceChanged(
                "The database changed while it was being copied; editing is disabled for this snapshot."
            )
        }
        let pragma = enabled ? "PRAGMA query_only = OFF" : "PRAGMA query_only = ON"
        let rc = sqlite3_exec(handle, pragma, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        editingEnabled = enabled
    }

    public func listObjects() throws -> [SQLiteTableInfo] {
        let handle = try requireOpenDB()
        var stmt: OpaquePointer?
        let sql = "SELECT name, type FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' ORDER BY type, name"
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }

        var rawItems: [(name: String, kind: SQLiteObjectKind)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = SQLiteFamilyManager.sqliteString(
                sqlite3_column_text(stmt, 0).map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
            )
            let typeStr = SQLiteFamilyManager.sqliteString(
                sqlite3_column_text(stmt, 1).map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
            )
            rawItems.append((name, typeStr == "view" ? .view : .table))
        }

        var results: [SQLiteTableInfo] = []
        results.reserveCapacity(rawItems.count)
        for item in rawItems {
            let quoted = SQLiteFamilyManager.quoteIdentifier(item.name)
            let columns = fetchColumns(db: handle, quotedTable: quoted)
            let rowidAlias = item.kind == .table ? resolveRowIDAlias(db: handle, table: item.name) : nil
            let rowCount = countRows(db: handle, quotedTable: quoted)
            results.append(
                SQLiteTableInfo(
                    name: item.name,
                    kind: item.kind,
                    rowCount: rowCount,
                    rowidAlias: rowidAlias,
                    columns: columns
                )
            )
        }
        return results
    }

    public func fetchRows(table: String, limit: Int = 100, offset: Int = 0) throws -> SQLiteQueryResult {
        let handle = try requireOpenDB()
        let quoted = SQLiteFamilyManager.quoteIdentifier(table)
        let rowidAlias = resolveRowIDAlias(db: handle, table: table)
        let sql: String
        if let rowidAlias {
            sql = "SELECT \(rowidAlias), * FROM \(quoted) LIMIT \(max(1, limit)) OFFSET \(max(0, offset))"
        } else {
            sql = "SELECT * FROM \(quoted) LIMIT \(max(1, limit)) OFFSET \(max(0, offset))"
        }

        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }

        let totalCols = Int(sqlite3_column_count(stmt))
        let startCol = rowidAlias != nil ? 1 : 0
        let columnNames = (startCol..<totalCols).map { idx in
            SQLiteFamilyManager.sqliteString(sqlite3_column_name(stmt, Int32(idx)))
        }

        var rows: [SQLiteRowRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rid: Int64? = rowidAlias != nil ? sqlite3_column_int64(stmt, 0) : nil
            let values = (startCol..<totalCols).map { idx in
                SQLiteFamilyManager.readCellValue(
                    stmt: stmt,
                    column: Int32(idx),
                    full: false,
                    textCap: SQLiteFamilyManager.previewByteCap
                )
            }
            rows.append(SQLiteRowRecord(rowid: rid, values: values))
        }
        return SQLiteQueryResult(columns: columnNames, rows: rows, isTruncated: false)
    }

    public func fetchRowDetail(table: String, rowid: Int64) throws -> SQLiteQueryResult {
        let handle = try requireOpenDB()
        guard let alias = resolveRowIDAlias(db: handle, table: table) else {
            throw EditorError.invalidInput("Table \"\(table)\" has no accessible rowid.")
        }
        let quoted = SQLiteFamilyManager.quoteIdentifier(table)
        let sql = "SELECT * FROM \(quoted) WHERE \(alias) = ?"
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowid)

        let colCount = Int(sqlite3_column_count(stmt))
        let columns = (0..<colCount).map { SQLiteFamilyManager.sqliteString(sqlite3_column_name(stmt, Int32($0))) }
        var rows: [SQLiteRowRecord] = []
        if sqlite3_step(stmt) == SQLITE_ROW {
            let values = (0..<colCount).map { idx in
                SQLiteFamilyManager.readCellValue(
                    stmt: stmt,
                    column: Int32(idx),
                    full: true,
                    textCap: SQLiteFamilyManager.detailByteCap
                )
            }
            rows.append(SQLiteRowRecord(rowid: rowid, values: values))
        }
        return SQLiteQueryResult(columns: columns, rows: rows, isTruncated: false)
    }

    public func executeReadOnlyQuery(_ sql: String, limit: Int = 1000) throws -> SQLiteQueryResult {
        let handle = try requireOpenDB()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_stmt_readonly(stmt) != 0 else {
            throw EditorError.sqliteReadOnlyRequired("Only read-only SQL statements are allowed here.")
        }

        let colCount = Int(sqlite3_column_count(stmt))
        let columns = (0..<colCount).map { SQLiteFamilyManager.sqliteString(sqlite3_column_name(stmt, Int32($0))) }
        var rows: [SQLiteRowRecord] = []
        var truncated = false
        let cap = max(1, limit)

        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                if rows.count >= cap {
                    truncated = true
                    break
                }
                let values = (0..<colCount).map { idx in
                    SQLiteFamilyManager.readCellValue(
                        stmt: stmt,
                        column: Int32(idx),
                        full: true,
                        textCap: SQLiteFamilyManager.detailByteCap
                    )
                }
                rows.append(SQLiteRowRecord(rowid: nil, values: values))
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                throw EditorError.sqliteError(code: stepRC, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
            }
        }
        return SQLiteQueryResult(columns: columns, rows: rows, isTruncated: truncated)
    }

    /// Updates one cell in the private copy using `wq_sqlite_bind_typed` semantics:
    /// preserves integer/float storage classes without clamping out-of-range integers,
    /// and refuses editing raw/truncated text values.
    public func updateCell(
        table: String,
        rowid: Int64,
        column: String,
        newText: String?,
        previousKind: SQLiteColumnKind
    ) throws {
        guard editingEnabled else {
            throw EditorError.readOnlyDocument("Enable editing mode before modifying rows.")
        }
        guard previousKind.isEditableAsText else {
            throw EditorError.readOnlyDocument("This column value cannot be edited safely as text.")
        }
        let handle = try requireOpenDB()
        guard let alias = resolveRowIDAlias(db: handle, table: table) else {
            throw EditorError.invalidInput("Table \"\(table)\" has no accessible rowid.")
        }

        let sql = "UPDATE \(SQLiteFamilyManager.quoteIdentifier(table)) SET \(SQLiteFamilyManager.quoteIdentifier(column)) = ? WHERE \(alias) = ?"
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }

        if let newText {
            try bindTypedValue(stmt: stmt, index: 1, text: newText, previousKind: previousKind)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_int64(stmt, 2, rowid)

        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw EditorError.sqliteError(code: stepRC, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        noteMutation()
    }

    public func deleteRow(table: String, rowid: Int64) throws {
        guard editingEnabled else {
            throw EditorError.readOnlyDocument("Enable editing mode before deleting rows.")
        }
        let handle = try requireOpenDB()
        guard let alias = resolveRowIDAlias(db: handle, table: table) else {
            throw EditorError.invalidInput("Table \"\(table)\" has no accessible rowid.")
        }
        let sql = "DELETE FROM \(SQLiteFamilyManager.quoteIdentifier(table)) WHERE \(alias) = ?"
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowid)
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw EditorError.sqliteError(code: stepRC, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        noteMutation()
    }

    /// Executes arbitrary SQL on the private copy (when editing is enabled) and returns changed row count.
    public func executeWriteSQL(_ sql: String) throws -> Int64 {
        guard editingEnabled else {
            throw EditorError.readOnlyDocument("Enable editing mode before running write SQL.")
        }
        let handle = try requireOpenDB()
        let before = sqlite3_total_changes64(handle)
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw EditorError.sqliteError(code: rc, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
        }
        let delta = sqlite3_total_changes64(handle) - before
        noteMutation()
        return delta
    }

    /// Streams a read-only SQL query to CSV (`wq_sqlite_export_csv`), deleting partial output on error/cancel.
    public func exportCSV(
        sql: String,
        to destinationURL: URL,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws {
        let handle = try requireOpenDB()
        let canonical = POSIXFileIO.canonicalVarURL(destinationURL)
        let fd: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        }
        if fd < 0 {
            throw EditorError.posixFailure(operation: "open(CSV)", code: errno, message: POSIXFileIO.errnoMessage(errno))
        }

        var stmt: OpaquePointer?
        var failure: Error?
        var buffer = Data()
        buffer.reserveCapacity(1 << 16)

        do {
            let prepRC = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let stmt else {
                throw EditorError.sqliteError(code: prepRC, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
            }
            guard sqlite3_stmt_readonly(stmt) != 0 else {
                throw EditorError.sqliteReadOnlyRequired("Only read-only statements can be exported as CSV.")
            }

            let count = sqlite3_column_count(stmt)
            for i in 0..<count {
                if i > 0 { buffer.append(0x2C) } // ','
                let name = SQLiteFamilyManager.sqliteString(sqlite3_column_name(stmt, i))
                Self.appendCSVField(into: &buffer, bytes: Data(name.utf8))
            }
            buffer.append(contentsOf: [0x0D, 0x0A]) // CRLF

            let cancelBox = isCancelled.map(SQLiteCancelBox.init)
            if let cancelBox {
                sqlite3_progress_handler(handle, 1000, sqliteProgressCallback, Unmanaged.passUnretained(cancelBox).toOpaque())
            }
            defer {
                if cancelBox != nil {
                    sqlite3_progress_handler(handle, 0, nil, nil)
                }
            }

            try withExtendedLifetime(cancelBox) {
                var stepRC = SQLITE_DONE
                while true {
                    stepRC = sqlite3_step(stmt)
                    if stepRC != SQLITE_ROW { break }
                    for i in 0..<count {
                        if i > 0 { buffer.append(0x2C) }
                        try Self.appendCSVColumn(into: &buffer, stmt: stmt, column: i, fd: fd)
                        if buffer.count >= (1 << 16) && i + 1 < count {
                            try Self.flushCSVBuffer(&buffer, fd: fd)
                            if isCancelled?() == true { throw EditorError.cancelled }
                        }
                    }
                    buffer.append(contentsOf: [0x0D, 0x0A])
                    if buffer.count >= (1 << 16) {
                        try Self.flushCSVBuffer(&buffer, fd: fd)
                        if isCancelled?() == true { throw EditorError.cancelled }
                    }
                }
                if stepRC != SQLITE_DONE {
                    if isCancelled?() == true { throw EditorError.cancelled }
                    throw EditorError.sqliteError(code: stepRC, message: SQLiteFamilyManager.sqliteErrorMessage(handle))
                }
                try Self.flushCSVBuffer(&buffer, fd: fd)
            }
        } catch {
            failure = error
        }

        if let stmt { sqlite3_finalize(stmt) }
        if Darwin.close(fd) != 0 && failure == nil {
            failure = EditorError.posixFailure(operation: "close(CSV)", code: errno, message: POSIXFileIO.errnoMessage(errno))
        }
        if let failure {
            try? FileManager().removeItem(at: canonical)
            throw failure
        }
    }

    /// Saves the edited private copy back to `sourceURL` via SQLite's online backup transaction
    /// (`wq_sqlite_save`), creating a self-contained pre-save logical backup (with old WAL checkpointed)
    /// and composing with Osmium's `EditorJournalBridge` when provided.
    public func save(
        backupRootURL: URL? = nil,
        context: EditorWriteContext? = nil,
        journalBridge: (any EditorJournalBridge)? = nil
    ) async throws -> SQLiteSaveReceipt {
        let handle = try requireOpenDB()
        guard let expectedState = sourceState else {
            throw EditorError.sqliteSourceChanged(
                "This snapshot has no stable source state and cannot be saved back."
            )
        }

        // A close requested across a journal suspension is honoured after the save finishes.
        activeSaveCount += 1
        defer {
            activeSaveCount -= 1
            releaseConnectionIfIdle()
        }

        // Refuse if an unfinished rollback journal exists on the target.
        let journalURL = SQLiteFamilyManager.sidecarURL(for: sourceURL, suffix: "-journal")
        if SQLiteFamilyManager.companionHoldsChanges(at: journalURL) {
            throw EditorError.sqliteHotJournal(
                "The target database has an unfinished rollback journal (-journal). Open and close the owning app first."
            )
        }

        guard let nowState = SQLiteFamilyManager.sourceState(at: sourceURL) else {
            throw EditorError.fileNotFound(sourceURL.path)
        }
        guard nowState == expectedState else {
            throw EditorError.sqliteSourceChanged(
                "The database changed since it was opened here. Saving was refused to avoid overwriting external changes."
            )
        }

        // Checkpoint the private copy into its main file and verify integrity.
        let ckpt = SQLiteFamilyManager.runPragmaInts(db: handle, sql: "PRAGMA wal_checkpoint(TRUNCATE)", count: 3)
        guard let ckpt, ckpt[0] == 0 else {
            throw EditorError.sqliteError(
                code: sqlite3_errcode(handle),
                message: "Could not checkpoint private copy: \(SQLiteFamilyManager.sqliteErrorMessage(handle))"
            )
        }
        if let problem = SQLiteFamilyManager.quickCheck(db: handle) {
            throw EditorError.sqliteIntegrityFailed("Edited copy failed SQLite quick_check: \(problem)")
        }

        // Capture previous main + WAL into a temporary staging folder and build a self-contained logical backup.
        let fm = FileManager()
        let stageDir = fm.temporaryDirectory.appendingPathComponent("osmium-sqlite-save-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageDir) }

        let keepMain = stageDir.appendingPathComponent("main")
        let keepWAL = stageDir.appendingPathComponent("wal")
        let walURL = SQLiteFamilyManager.sidecarURL(for: sourceURL, suffix: "-wal")
        let walStamp = try? POSIXFileIO.captureGeneration(at: walURL)
        let walExists = walStamp != nil
        let hasWAL = (walStamp?.size ?? 0) > 0

        try Self.streamCopy(from: sourceURL, to: keepMain)
        if hasWAL {
            try Self.streamCopy(from: walURL, to: keepWAL)
        }

        guard SQLiteFamilyManager.sourceState(at: sourceURL) == expectedState else {
            throw EditorError.sqliteSourceChanged(
                "The database changed while preparing the safety backup. Nothing was written."
            )
        }

        let logicalTempURL = stageDir.appendingPathComponent("previous.sqlite")
        try SQLiteFamilyManager.createLogicalBackupCopy(
            mainURL: keepMain,
            walURL: hasWAL ? keepWAL : nil,
            destinationURL: logicalTempURL
        )

        // Persist backup unit on disk if caller supplied a backup root.
        var backupUnitDir: URL?
        var logicalBackupMainURL: URL?
        if let backupRootURL {
            let unitDir = backupRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: unitDir, withIntermediateDirectories: true)
            let destMain = unitDir.appendingPathComponent(sourceURL.lastPathComponent)
            try fm.copyItem(at: logicalTempURL, to: destMain)
            if walExists {
                let destEmptyWAL = SQLiteFamilyManager.sidecarURL(for: destMain, suffix: "-wal")
                fm.createFile(atPath: destEmptyWAL.path, contents: Data())
            }
            backupUnitDir = unitDir
            logicalBackupMainURL = destMain
        }

        // Compose with Osmium's journal & version backup store if provided.
        let writeContext = context ?? EditorWriteContext.forFileURL(sourceURL, note: "SQLite transactional save")
        var prepared: EditorPreparedTransaction?
        if let journalBridge {
            let logicalBackupData = try Data(contentsOf: logicalTempURL, options: .uncached)
            let targetCopyData = try Data(contentsOf: copyURL, options: .uncached)
            var companions: [EditorBackupEntry] = []
            if walExists {
                companions.append(
                    EditorBackupEntry(
                        relativePath: walURL.lastPathComponent,
                        existed: true,
                        data: Data()
                    )
                )
            }
            prepared = try await journalBridge.prepareBackupAndJournal(
                context: writeContext,
                primaryBeforeData: logicalBackupData,
                companionBeforeEntries: companions,
                targetData: targetCopyData,
                backupDirection: .preWriteBackup
            )
        }

        // Final optimistic-concurrency check before SQLite destination transaction.
        guard SQLiteFamilyManager.sourceState(at: sourceURL) == expectedState else {
            if let backupUnitDir { try? fm.removeItem(at: backupUnitDir) }
            if let prepared, let journalBridge {
                await journalBridge.failTransaction(
                    prepared,
                    errorMessage: "Database changed externally before install.",
                    needsManualResolution: false
                )
            }
            throw EditorError.sqliteSourceChanged(
                "The database changed before saving could start. Nothing was written."
            )
        }

        var installed = false
        do {
            if let prepared, let journalBridge {
                try await journalBridge.markWriting(transactionID: prepared.transactionID)
            }
            try SQLiteFamilyManager.installCopy(handle, into: sourceURL)
            installed = true

            // Verify the installed database itself, read-only, against
            // the edited copy — not the copy against itself.
            try SQLiteFamilyManager.verifyInstalled(
                installedURL: sourceURL,
                againstCopyURL: copyURL
            )

            guard let updatedState = SQLiteFamilyManager.sourceState(at: sourceURL) else {
                throw EditorError.verificationFailed("Could not restat saved SQLite database.")
            }

            // From here the database is written and verified. A journal
            // failure must not be reported as a plain save failure.
            var commitReceipt: EditorCommitReceipt?
            var journalErrorMessage: String?
            if let prepared, let journalBridge {
                do {
                    try await journalBridge.markVerifying(transactionID: prepared.transactionID)
                    // Version blob is the logical content (the copy);
                    // verification above already checked the installed
                    // file independently. Reading only the main file
                    // here would miss any frames still in -wal.
                    let committedData = try Data(contentsOf: copyURL, options: .uncached)
                    commitReceipt = try await journalBridge.completeTransaction(
                        prepared,
                        context: writeContext,
                        committedData: committedData,
                        companionAfterEntries: [],
                        commitDirection: .postWriteCommit
                    )
                } catch {
                    journalErrorMessage = error.localizedDescription
                    await journalBridge.failTransaction(
                        prepared,
                        errorMessage: "Database installed and verified, but journal completion failed: \(error.localizedDescription)",
                        needsManualResolution: true
                    )
                }
            }

            sourceState = updatedState
            dirty = false
            return SQLiteSaveReceipt(
                newSourceState: updatedState,
                backupDirectoryURL: backupUnitDir,
                logicalBackupMainURL: logicalBackupMainURL,
                commitReceipt: commitReceipt,
                journalErrorMessage: journalErrorMessage
            )
        } catch {
            if installed {
                // Verification (or restat) failed after the install:
                // roll the previous logical backup back in and verify
                // that, instead of leaving a bad database behind.
                do {
                    var backupDB: OpaquePointer?
                    let openRC = logicalTempURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return SQLITE_CANTOPEN }
                        return sqlite3_open_v2(
                            ptr,
                            &backupDB,
                            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,
                            nil
                        )
                    }
                    guard openRC == SQLITE_OK, let backupDB else {
                        if let backupDB { sqlite3_close(backupDB) }
                        throw EditorError.sqliteError(code: openRC, message: "Could not open rollback backup.")
                    }
                    defer { sqlite3_close(backupDB) }
                    try SQLiteFamilyManager.installCopy(backupDB, into: sourceURL)
                    try SQLiteFamilyManager.verifyInstalled(
                        installedURL: sourceURL,
                        againstCopyURL: logicalTempURL
                    )
                    sourceState = SQLiteFamilyManager.sourceState(at: sourceURL)
                    if let prepared, let journalBridge {
                        await journalBridge.failTransaction(
                            prepared,
                            errorMessage: "Rolled back after install verification error: \(error.localizedDescription)",
                            needsManualResolution: false
                        )
                    }
                } catch let rollbackError {
                    sourceState = SQLiteFamilyManager.sourceState(at: sourceURL)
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
            if let prepared, let journalBridge {
                await journalBridge.failTransaction(
                    prepared,
                    errorMessage: error.localizedDescription,
                    needsManualResolution: false
                )
            }
            throw error
        }
    }

    // MARK: - Private Helpers

    private func requireOpenDB() throws -> OpaquePointer {
        guard let connection, !closeRequested else {
            throw EditorError.sqliteError(code: SQLITE_MISUSE, message: "Database session is closed.")
        }
        return connection.handle
    }

    private func noteMutation() {
        dirty = true
        generation += 1
    }

    private func fetchColumns(db: OpaquePointer, quotedTable: String) -> [String] {
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_xinfo(\(quotedTable))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var cols: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 1) {
                cols.append(SQLiteFamilyManager.sqliteString(UnsafeRawPointer(ptr).assumingMemoryBound(to: CChar.self)))
            }
        }
        return cols
    }

    private func countRows(db: OpaquePointer, quotedTable: String) -> Int64? {
        var stmt: OpaquePointer?
        let sql = "SELECT count(*) FROM \(quotedTable)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private func resolveRowIDAlias(db: OpaquePointer, table: String) -> String? {
        let quoted = SQLiteFamilyManager.quoteIdentifier(table)
        let lowerNames = Set(fetchColumns(db: db, quotedTable: quoted).map { $0.lowercased() })
        for alias in ["rowid", "_rowid_", "oid"] {
            if lowerNames.contains(alias) { continue }
            var stmt: OpaquePointer?
            let probe = "SELECT \(alias) FROM \(quoted) LIMIT 0"
            let ok = sqlite3_prepare_v2(db, probe, -1, &stmt, nil) == SQLITE_OK
            sqlite3_finalize(stmt)
            return ok ? alias : nil
        }
        return nil
    }

    private func bindTypedValue(stmt: OpaquePointer, index: Int32, text: String, previousKind: SQLiteColumnKind) throws {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if previousKind == .integer, let exactInt = SQLiteFamilyManager.parseExactInteger(trimmed) {
            sqlite3_bind_int64(stmt, index, exactInt)
            return
        }
        if (previousKind == .float || previousKind == .integer) {
            let scanner = Scanner(string: trimmed)
            scanner.locale = Locale(identifier: "en_US_POSIX")
            scanner.charactersToBeSkipped = nil
            if let doubleVal = scanner.scanDouble(), scanner.isAtEnd, doubleVal.isFinite {
                sqlite3_bind_double(stmt, index, doubleVal)
                return
            }
        }
        guard let utf8 = text.data(using: .utf8) else {
            throw EditorError.encodingFailed("Value cannot be encoded as UTF-8.")
        }
        if utf8.isEmpty {
            sqlite3_bind_text(stmt, index, "", 0, sqliteTransient)
        } else {
            utf8.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress
                sqlite3_bind_text(stmt, index, ptr, Int32(utf8.count), sqliteTransient)
            }
        }
    }

    private static func streamCopy(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager()
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw EditorError.posixFailure(operation: "createFile", code: errno, message: POSIXFileIO.errnoMessage(errno))
        }
        let inFD = try POSIXFileIO.openRegularForReading(at: sourceURL)
        defer { Darwin.close(inFD) }
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        let chunkSize = 1024 * 1024
        var offset: UInt64 = 0
        while true {
            let chunk = try POSIXFileIO.preadRange(fd: inFD, offset: offset, length: chunkSize, requireExactLength: false)
            if !chunk.isEmpty {
                try outHandle.write(contentsOf: chunk)
                offset += UInt64(chunk.count)
            }
            if chunk.count < chunkSize { break }
        }
    }

    private static func appendCSVField(into buffer: inout Data, bytes: Data) {
        let needsQuote = bytes.contains { b in
            b == 0x2C || b == 0x22 || b == 0x0D || b == 0x0A
        }
        if !needsQuote {
            buffer.append(bytes)
            return
        }
        buffer.append(0x22)
        for byte in bytes {
            if byte == 0x22 {
                buffer.append(0x22)
            }
            buffer.append(byte)
        }
        buffer.append(0x22)
    }

    private static func appendCSVColumn(into buffer: inout Data, stmt: OpaquePointer, column: Int32, fd: Int32) throws {
        switch sqlite3_column_type(stmt, column) {
        case SQLITE_NULL:
            return
        case SQLITE_INTEGER:
            let s = "\(sqlite3_column_int64(stmt, column))"
            appendCSVField(into: &buffer, bytes: Data(s.utf8))
        case SQLITE_FLOAT:
            let s = SQLiteFamilyManager.formatReal(sqlite3_column_double(stmt, column))
            appendCSVField(into: &buffer, bytes: Data(s.utf8))
        case SQLITE_BLOB:
            buffer.append(contentsOf: "base64:".utf8)
            let length = max(0, Int(sqlite3_column_bytes(stmt, column)))
            guard let ptr = sqlite3_column_blob(stmt, column), length > 0 else { return }
            let pieceSize = 3 * 16384
            var offset = 0
            while offset < length {
                let size = min(pieceSize, length - offset)
                let chunk = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr.advanced(by: offset)), count: size, deallocator: .none)
                buffer.append(chunk.base64EncodedData())
                offset += size
                if buffer.count >= (1 << 16) {
                    try flushCSVBuffer(&buffer, fd: fd)
                }
            }
        default:
            let length = max(0, Int(sqlite3_column_bytes(stmt, column)))
            if let ptr = sqlite3_column_text(stmt, column), length > 0 {
                appendCSVField(into: &buffer, bytes: Data(bytes: ptr, count: length))
            }
        }
    }

    private static func flushCSVBuffer(_ buffer: inout Data, fd: Int32) throws {
        guard !buffer.isEmpty else { return }
        try buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), buffer.count - written)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw EditorError.posixFailure(operation: "write(CSV)", code: err, message: POSIXFileIO.errnoMessage(err))
                }
                if n == 0 {
                    throw EditorError.posixFailure(operation: "write(CSV)", code: EIO, message: POSIXFileIO.errnoMessage(EIO))
                }
                written += n
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }
}
