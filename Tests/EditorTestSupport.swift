import Foundation
import SQLite3
import XCTest
@testable import Osmium

/// Shared fixtures for the viewer/editor tests.
enum EditorTestSupport {
    static func makeWorkspace() throws -> (root: URL, paths: StoragePaths) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumEditorTests-\(UUID().uuidString)", isDirectory: true)
        let documents = base.appendingPathComponent("Documents", isDirectory: true)
        let support = base.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let paths = StoragePaths(rootDirectory: support)
        try paths.ensureDirectoriesExist()
        return (base, paths)
    }

    static func makeServices(paths: StoragePaths) -> EditorEngineServices {
        EditorEngineServices(
            journalBridge: OsmiumEditorJournalBridge(
                blobStore: JSONBlobStore(paths: paths),
                versionStore: JSONVersionStore(paths: paths),
                journalStore: JSONJournalStore(paths: paths)
            ),
            inspectorRootURL: paths.rootDirectory.appendingPathComponent("Inspectors", isDirectory: true)
        )
    }

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    /// Minimal valid single-arch Mach-O header used for routing only.
    static func machOHeader() -> Data {
        var bytes = Data()
        bytes.append(contentsOf: [0xCF, 0xFA, 0xED, 0xFE]) // MH_MAGIC_64 little-endian
        bytes.append(contentsOf: [0x0C, 0x00, 0x00, 0x01]) // cputype ARM64
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // cpusubtype
        bytes.append(contentsOf: [0x02, 0x00, 0x00, 0x00]) // filetype MH_EXECUTE
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // ncmds
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // sizeofcmds
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // flags
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // reserved
        return bytes
    }

    /// Creates a real SQLite database through the system library.
    static func makeSQLiteDatabase(at url: URL, statements: [String]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw EditorError.sqliteError(code: rc, message: "Could not create the test database.")
        }
        defer { sqlite3_close(handle) }
        for statement in statements {
            var error: UnsafeMutablePointer<CChar>?
            let stepRC = sqlite3_exec(handle, statement, nil, nil, &error)
            if stepRC != SQLITE_OK {
                let message = error.map { String(cString: $0) } ?? "unknown"
                sqlite3_free(error)
                throw EditorError.sqliteError(code: stepRC, message: message)
            }
        }
    }
}
