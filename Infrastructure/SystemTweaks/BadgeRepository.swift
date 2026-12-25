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
        return BadgeWriteResult(receipt: receipt, activation: .respring)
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
        return BadgeWriteResult(receipt: receipt, activation: .respring)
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
        if FileManager().fileExists(atPath: backupSnapshotURL.path) {
            try FileManager().removeItem(at: backupSnapshotURL)
        }
        return BadgeWriteResult(receipt: receipt, activation: .respring)
    }

    // MARK: - Transactional SQLite Mutation

    private func mutateDatabase(
        captureBackup: Bool,
        note: String,
        mutation: @Sendable (OpaquePointer) throws -> Void,
        verify: @Sendable ([String: String]) throws -> Void
    ) async throws -> WriteReceipt {
        let baseState = try executor.readSnapshot(at: databaseURL)
        guard baseState.snapshot.existed, let originalBytes = baseState.data else {
            throw SystemTweaksError.ioFailed("applicationState.db not found at \(databaseURL.path).")
        }

        if captureBackup {
            let (currentBadges, _) = try executor.lease.withAccess(to: databaseURL) {
                try Self.readBadgesAndApps(at: databaseURL)
            }
            // The backup snapshot is the original baseline: capture it
            // only the first time (restore deletes it, so the next
            // mutation captures a fresh baseline). Overwriting it on
            // every mutation would move the baseline to the last edit.
            // A corrupt existing snapshot throws instead of being
            // silently replaced.
            if try await loadBackupSnapshot() == nil {
                let snapshot = BadgeBackupSnapshot(createdAt: Date(), badges: currentBadges)
                let encoded = try AtomicFileIO.makeEncoder().encode(snapshot)
                try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
                try AtomicFileIO.writeAtomically(encoded, to: backupSnapshotURL)
            }
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-badge-work-\(UUID().uuidString)", isDirectory: true)
        try FileManager().createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager().removeItem(at: workDir) }

        let workDBURL = workDir.appendingPathComponent("applicationState.db", isDirectory: false)
        try originalBytes.write(to: workDBURL)

        // Copy optional WAL/SHM sidecars if present on disk so pending WAL frames are included.
        try executor.lease.withAccess(to: databaseURL) {
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
                if FileManager().fileExists(atPath: sidecar.path) {
                    // A sidecar that cannot be copied means pending WAL
                    // frames would be lost; fail instead of proceeding
                    // with a silently incomplete working copy.
                    let bytes = try Data(contentsOf: sidecar)
                    try bytes.write(to: URL(fileURLWithPath: workDBURL.path + suffix))
                }
            }
        }

        try Self.runSQLiteTransaction(at: workDBURL, mutation: mutation)
        let (stagedBadges, _) = try Self.readBadgesAndApps(at: workDBURL)
        try verify(stagedBadges)

        let updatedBytes = try Data(contentsOf: workDBURL, options: .uncached)
        let request = AuthorizedWriteRequest(
            asset: asset,
            targetURL: databaseURL,
            targetData: updatedBytes,
            expectedBaseSnapshot: baseState.snapshot,
            strategy: writeStrategy,
            note: note,
            postWriteValidator: { rereadData in
                guard let rereadData, !rereadData.isEmpty else {
                    throw SystemTweaksError.writeVerificationFailed("applicationState.db missing after commit.")
                }
            }
        )

        let receipt = try await executor.commit(request)

        // Remove stale WAL/SHM sidecars after committing the checkpointed
        // database file. Failure here is reported: a stale -wal left
        // behind would overlay the committed database on next open.
        do {
            try executor.lease.withAccess(to: databaseURL) {
                for suffix in ["-wal", "-shm"] {
                    let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
                    if FileManager().fileExists(atPath: sidecar.path) {
                        try FileManager().removeItem(at: sidecar)
                    }
                }
            }
        } catch {
            throw SystemTweaksError.ioFailed(
                "Badge database was committed, but stale -wal/-shm sidecars could not be removed: \(error.localizedDescription)"
            )
        }

        // Independent SQLite readback verification on the committed database.
        let (rereadBadges, _) = try executor.lease.withAccess(to: databaseURL) {
            try Self.readBadgesAndApps(at: databaseURL)
        }
        try verify(rereadBadges)
        return receipt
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
        mutation: (OpaquePointer) throws -> Void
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
        guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            throw SystemTweaksError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
        }
        committed = true

        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &checkStmt, nil) == SQLITE_OK, let checkStmt {
            defer { sqlite3_finalize(checkStmt) }
            if sqlite3_step(checkStmt) == SQLITE_ROW, let cstr = sqlite3_column_text(checkStmt, 0) {
                let status = String(cString: cstr)
                guard status.lowercased() == "ok" else {
                    throw SystemTweaksError.sqliteFailed("Integrity check failed: \(status)")
                }
            }
        }
    }

    private static func readBadgesAndApps(at url: URL) throws -> ([String: String], Set<String>) {
        guard FileManager().fileExists(atPath: url.path) else {
            throw SystemTweaksError.ioFailed("applicationState.db not found at \(url.path).")
        }
        let db = try openDB(at: url, readWrite: false)
        defer { sqlite3_close(db) }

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

        badgeKey.withCString { cstr in
            _ = sqlite3_bind_text(stmt, 1, cstr, -1, sqliteTransient)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cstr = sqlite3_column_text(stmt, 0) else { continue }
            let bundleID = String(cString: cstr)
            let value = decodeBadgeColumn(stmt, index: 1)
            if !value.isEmpty {
                badges[bundleID] = value
            }
            knownIDs.insert(bundleID)
        }

        let allSQL = "SELECT application_identifier FROM application_identifier_tab"
        var allStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, allSQL, -1, &allStmt, nil) == SQLITE_OK, let allStmt {
            defer { sqlite3_finalize(allStmt) }
            while sqlite3_step(allStmt) == SQLITE_ROW {
                if let cstr = sqlite3_column_text(allStmt, 0) {
                    let bundleID = String(cString: cstr)
                    if !bundleID.isEmpty { knownIDs.insert(bundleID) }
                }
            }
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
        text.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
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
