// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (BadgeStore.swift).
import Foundation
import SQLite3

/// Reads and edits Home Screen app badges in FrontBoard's `applicationState.db`
/// (`SBApplicationBadgeKey`) using caller-authorized URLs and Osmium transactions.
public actor BadgeRepository: BadgeRepositoryProtocol {
    public static let defaultDatabasePath = "/private/var/mobile/Library/FrontBoard/applicationState.db"
    public static let badgeKey = "SBApplicationBadgeKey"

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let databaseURL: URL
    private let storageDirectory: URL
    private let executor: AuthorizedFileTransactionExecutor
    private let writeStrategy: AuthorizedWriteStrategy

    public init(
        databaseURL: URL = URL(fileURLWithPath: BadgeRepository.defaultDatabasePath),
        storageDirectory: URL,
        executor: AuthorizedFileTransactionExecutor,
        writeStrategy: AuthorizedWriteStrategy = .atomicReplace
    ) {
        self.databaseURL = databaseURL.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.executor = executor
        self.writeStrategy = writeStrategy
    }

    private var backupSnapshotURL: URL {
        storageDirectory.appendingPathComponent("badges-backup.json", isDirectory: false)
    }

    private var asset: Asset {
        Asset(
            id: "frontboard-badges:\(databaseURL.lastPathComponent)",
            kind: .file,
            logicalKey: databaseURL.path
        )
    }

    public func loadBackupSnapshot() async throws -> BadgeBackupSnapshot? {
        guard FileManager().fileExists(atPath: backupSnapshotURL.path) else { return nil }
        let data = try Data(contentsOf: backupSnapshotURL)
        return try AtomicFileIO.makeDecoder().decode(BadgeBackupSnapshot.self, from: data)
    }

    public func loadBadges(displayNameMap: [String: String] = [:]) async throws -> [AppBadgeItem] {
        let (badges, knownIDs) = try executor.lease.withAccess(to: databaseURL) {
            try Self.readBadgesAndApps(at: databaseURL)
        }
        var allIDs = knownIDs
        for bundleID in displayNameMap.keys {
            allIDs.insert(bundleID)
        }

        let items = allIDs.map { bundleID -> AppBadgeItem in
            let fallbackName = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
            return AppBadgeItem(
                bundleID: bundleID,
                displayName: displayNameMap[bundleID] ?? fallbackName,
                badge: badges[bundleID] ?? ""
            )
        }

        return items.sorted { a, b in
            let aHas = !a.badge.isEmpty
            let bHas = !b.badge.isEmpty
            if aHas != bHas { return aHas }
            let aNamed = displayNameMap[a.bundleID] != nil
            let bNamed = displayNameMap[b.bundleID] != nil
            if aNamed != bNamed { return aNamed }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    public func setBadge(_ value: String, for bundleID: String) async throws -> BadgeWriteResult {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExpected = (trimmed == "0") ? "" : trimmed
        let receipt = try await mutateDatabase(
            captureBackup: true,
            note: normalizedExpected.isEmpty ? "Clear badge for \(bundleID)" : "Set badge for \(bundleID)",
            mutation: { db in
                try Self.writeBadge(trimmed, for: bundleID, in: db)
            },
            verify: { badges in
                let observed = badges[bundleID] ?? ""
                guard observed == normalizedExpected else {
                    throw SystemTweaksError.writeVerificationFailed(
                        "Badge verification failed for \(bundleID): expected '\(normalizedExpected)', got '\(observed)'."
                    )
                }
            }
        )
        return BadgeWriteResult(receipt: receipt, activation: .rebootRequired(forbidsRespring: false))
    }

    public func clearAllBadges() async throws -> BadgeWriteResult {
        let receipt = try await mutateDatabase(
            captureBackup: true,
            note: "Clear all app badges",
            mutation: { db in
                try Self.clearAllBadges(in: db)
            },
            verify: { badges in
                guard badges.isEmpty else {
                    throw SystemTweaksError.writeVerificationFailed("Expected 0 badges after clearAllBadges, found \(badges.count).")
                }
            }
        )
        return BadgeWriteResult(receipt: receipt, activation: .rebootRequired(forbidsRespring: false))
    }

    public func restoreBackup() async throws -> BadgeWriteResult {
        guard let snapshot = try await loadBackupSnapshot() else {
            throw SystemTweaksError.missingOriginalBaseline("No badge backup snapshot found.")
        }
        let expectedBadges = snapshot.badges
        let receipt = try await mutateDatabase(
            captureBackup: false,
            note: "Restore \(expectedBadges.count) app badge(s)",
            mutation: { db in
                try Self.clearAllBadges(in: db)
                for (bundleID, badge) in expectedBadges {
                    try Self.writeBadge(badge, for: bundleID, in: db)
                }
            },
            verify: { badges in
                guard badges == expectedBadges else {
                    throw SystemTweaksError.writeVerificationFailed("Restored badges did not match backup snapshot.")
                }
            }
        )
        // Restore already committed; backup-removal failure must not
        // report the restore as failed. Best-effort cleanup.
        if FileManager().fileExists(atPath: backupSnapshotURL.path) {
            try? FileManager().removeItem(at: backupSnapshotURL)
        }
        return BadgeWriteResult(receipt: receipt, activation: .rebootRequired(forbidsRespring: false))
    }

    // MARK: - Transactional SQLite Mutation

    /// Direct live-database transaction (upstream Facet): one lease
    /// wraps backup capture, BEGIN IMMEDIATE, mutation, in-transaction
    /// verification and COMMIT on FrontBoard's own database. The old
    /// copy-to-workspace + whole-file overwrite + sidecar deletion
    /// fought the live FrontBoard connection and burned ~8 uncached
    /// acquisitions per edit.
    private func mutateDatabase(
        captureBackup: Bool,
        note: String,
        mutation: @escaping @Sendable (OpaquePointer) throws -> Void,
        verify: @escaping @Sendable ([String: String]) throws -> Void
    ) async throws -> WriteReceipt? {
        _ = note
        // Backup snapshot is the original baseline: capture only the
        // first time (restore deletes it). A corrupt existing
        // snapshot throws instead of being silently replaced.
        var needsBackup = false
        if captureBackup {
            needsBackup = try await loadBackupSnapshot() == nil
        }
        try executor.lease.withAccess(to: databaseURL) {
            if needsBackup {
                let (currentBadges, _) = try Self.readBadgesAndApps(at: databaseURL)
                let snapshot = BadgeBackupSnapshot(createdAt: Date(), badges: currentBadges)
                let encoded = try AtomicFileIO.makeEncoder().encode(snapshot)
                try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
                try AtomicFileIO.writeAtomically(encoded, to: backupSnapshotURL)
            }
            try Self.runSQLiteTransaction(at: databaseURL, mutation: mutation, verify: verify)
            // Independent readback on a fresh connection. Failure here
            // is post-commit: say so instead of plain failure.
            do {
                let (rereadBadges, _) = try Self.readBadgesAndApps(at: databaseURL)
                try verify(rereadBadges)
            } catch {
                throw SystemTweaksError.writeVerificationFailed(
                    "Badge changes committed but readback verification failed: \(error.localizedDescription)")
            }
        }
        // No journal receipt: verification is the in-transaction and
        // fresh-connection readback above, reported honestly as such.
        return nil
    }

    // MARK: - SQLite Helpers

    private static func openDB(at url: URL, readWrite: Bool) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = readWrite ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if let db { sqlite3_close(db) }
            throw SystemTweaksError.sqliteFailed(message)
        }
        sqlite3_busy_timeout(handle, 3000)
        return handle
    }

    private static func runSQLiteTransaction(
        at url: URL,
        mutation: (OpaquePointer) throws -> Void,
        verify: (([String: String]) throws -> Void)? = nil
    ) throws {
        let db = try openDB(at: url, readWrite: true)
        var committed = false
        defer {
            if !committed {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            }
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
            sqlite3_close(db)
        }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        try mutation(db)
        if let verify {
            // Verify on the same connection before COMMIT so a
            // mismatch rolls back instead of landing.
            let (badges, _) = try readBadgesAndApps(db: db)
            try verify(badges)
        }
        // Integrity check BEFORE commit: failing after COMMIT would
        // report failure for data already landed (fake failure).
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        var checkRows: [String] = []
        var stepResult = sqlite3_step(checkStmt)
        while stepResult == SQLITE_ROW {
            if let text = sqlite3_column_text(checkStmt, 0) {
                checkRows.append(String(cString: text))
            }
            stepResult = sqlite3_step(checkStmt)
        }
        let finalizeResult = sqlite3_finalize(checkStmt)
        guard stepResult == SQLITE_DONE, finalizeResult == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        let checkStatus: String? = checkRows.count == 1 ? checkRows.first : checkRows.joined(separator: "; ")
        guard checkStatus?.lowercased() == "ok" else {
            throw SystemTweaksError.sqliteFailed(
                "Integrity check failed: \(checkStatus ?? "no result")")
        }
        guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        committed = true
    }

    private static func readBadgesAndApps(at url: URL) throws -> ([String: String], Set<String>) {
        guard FileManager().fileExists(atPath: url.path) else {
            throw SystemTweaksError.ioFailed("applicationState.db not found at \(url.path).")
        }
        let db = try openDB(at: url, readWrite: false)
        defer { sqlite3_close(db) }
        return try readBadgesAndApps(db: db)
    }

    private static func readBadgesAndApps(db: OpaquePointer) throws -> ([String: String], Set<String>) {

        var badges: [String: String] = [:]
        var knownIDs = Set<String>()

        let badgeSQL = """
            SELECT a.application_identifier, kvs.value
            FROM kvs
            JOIN application_identifier_tab a ON kvs.application_identifier = a.id
            JOIN key_tab k ON kvs.key = k.id
            WHERE k.key = ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, badgeSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let bindResult = badgeKey.withCString { cstr in
            sqlite3_bind_text(stmt, 1, cstr, -1, sqliteTransient)
        }
        guard bindResult == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        var badgeStep = sqlite3_step(stmt)
        while badgeStep == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                let bundleID = String(cString: cstr)
                let value = decodeBadgeColumn(stmt, index: 1)
                if !value.isEmpty {
                    badges[bundleID] = value
                }
                knownIDs.insert(bundleID)
            }
            badgeStep = sqlite3_step(stmt)
        }
        guard badgeStep == SQLITE_DONE else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }

        let allSQL = "SELECT application_identifier FROM application_identifier_tab"
        var allStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, allSQL, -1, &allStmt, nil) == SQLITE_OK, let allStmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(allStmt) }
        var allStep = sqlite3_step(allStmt)
        while allStep == SQLITE_ROW {
            if let cstr = sqlite3_column_text(allStmt, 0) {
                let bundleID = String(cString: cstr)
                if !bundleID.isEmpty { knownIDs.insert(bundleID) }
            }
            allStep = sqlite3_step(allStmt)
        }
        guard allStep == SQLITE_DONE else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }

        return (badges, knownIDs)
    }

    private static func decodeBadgeColumn(_ stmt: OpaquePointer, index: Int32) -> String {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER:
            let v = sqlite3_column_int64(stmt, index)
            return v == 0 ? "" : String(v)
        case SQLITE_FLOAT:
            let v = Int64(sqlite3_column_double(stmt, index))
            return v == 0 ? "" : String(v)
        case SQLITE_TEXT:
            if let cstr = sqlite3_column_text(stmt, index) {
                return String(cString: cstr)
            }
            return ""
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(stmt, index) else { return "" }
            let length = Int(sqlite3_column_bytes(stmt, index))
            let data = Data(bytes: bytes, count: length)
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                if let num = plist as? NSNumber {
                    return num.int64Value == 0 ? "" : num.stringValue
                }
                if let str = plist as? String {
                    return str
                }
            }
            return ""
        default:
            return ""
        }
    }

    private static func writeBadge(_ value: String, for bundleID: String, in db: OpaquePointer) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0" {
            let delSQL = """
                DELETE FROM kvs
                WHERE application_identifier IN (SELECT id FROM application_identifier_tab WHERE application_identifier = ?)
                  AND key IN (SELECT id FROM key_tab WHERE key = ?)
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, delSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            bundleID.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
            badgeKey.withCString { _ = sqlite3_bind_text(stmt, 2, $0, -1, sqliteTransient) }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            return
        }

        try execBind1(db, sql: "INSERT OR IGNORE INTO application_identifier_tab (application_identifier) VALUES (?)", text: bundleID)
        try execBind1(db, sql: "INSERT OR IGNORE INTO key_tab (key) VALUES (?)", text: badgeKey)

        guard let appRowID = queryID(db, sql: "SELECT id FROM application_identifier_tab WHERE application_identifier = ?", text: bundleID),
              let keyRowID = queryID(db, sql: "SELECT id FROM key_tab WHERE key = ?", text: badgeKey) else {
            throw SystemTweaksError.sqliteFailed("Failed to resolve application_identifier / key row IDs.")
        }

        var exists = false
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT 1 FROM kvs WHERE application_identifier = ? AND key = ?", -1, &checkStmt, nil) == SQLITE_OK, let checkStmt {
            defer { sqlite3_finalize(checkStmt) }
            sqlite3_bind_int64(checkStmt, 1, appRowID)
            sqlite3_bind_int64(checkStmt, 2, keyRowID)
            exists = sqlite3_step(checkStmt) == SQLITE_ROW
        }

        let writeSQL = exists
            ? "UPDATE kvs SET value = ? WHERE application_identifier = ? AND key = ?"
            : "INSERT INTO kvs (value, application_identifier, key) VALUES (?, ?, ?)"

        var writeStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, writeSQL, -1, &writeStmt, nil) == SQLITE_OK, let writeStmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(writeStmt) }

        if let num = Int64(trimmed) {
            sqlite3_bind_int64(writeStmt, 1, num)
        } else {
            trimmed.withCString { _ = sqlite3_bind_text(writeStmt, 1, $0, -1, sqliteTransient) }
        }
        sqlite3_bind_int64(writeStmt, 2, appRowID)
        sqlite3_bind_int64(writeStmt, 3, keyRowID)

        guard sqlite3_step(writeStmt) == SQLITE_DONE else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func clearAllBadges(in db: OpaquePointer) throws {
        let delSQL = "DELETE FROM kvs WHERE key IN (SELECT id FROM key_tab WHERE key = ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, delSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        badgeKey.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func execBind1(_ db: OpaquePointer, sql: String, text: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let bindResult = text.withCString { sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
        guard bindResult == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func queryID(_ db: OpaquePointer, sql: String, text: String) -> Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        text.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }
}
