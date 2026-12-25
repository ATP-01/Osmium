import Foundation
import XCTest
@testable import Osmium

/// mode routing: real header, extension and encoding decisions.
final class FileModeRouterTests: XCTestCase {
    private var workspace: URL!
    private var paths: StoragePaths!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let made = try EditorTestSupport.makeWorkspace()
        workspace = made.root
        paths = made.paths
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        workspace = nil
        paths = nil
        try super.tearDownWithError()
    }

    private func detect(fileName: String, bytes: Data) throws -> FileModeSuggestion {
        let url = workspace.appendingPathComponent(fileName)
        try EditorTestSupport.write(bytes, to: url)
        return try FileModeRouter().detect(at: url)
    }

    func testSQLiteHeaderRoutesToSQLite() throws {
        let head = Data("SQLite format 3\0".utf8) + Data(repeating: 0, count: 100)
        let suggestion = try detect(fileName: "notes.db", bytes: head)
        XCTAssertEqual(suggestion.mode, .sqlite)
        XCTAssertEqual(suggestion.reason, .sqliteHeader)
        XCTAssertEqual(suggestion.detectedKind, .sqlite)
    }

    func testBinaryPlistHeaderRoutesToPlist() throws {
        let head = Data("bplist00".utf8) + Data(repeating: 0, count: 32)
        let suggestion = try detect(fileName: "payload.bin", bytes: head)
        XCTAssertEqual(suggestion.mode, .plist)
        XCTAssertEqual(suggestion.reason, .binaryPlistHeader)
    }

    func testXMLPlistRoutesToPlistButGenericXMLStaysText() throws {
        let plist = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
        XCTAssertEqual(try detect(fileName: "Info.plist", bytes: plist).mode, .plist)

        let generic = Data("<?xml version=\"1.0\"?><root><child/></root>".utf8)
        let text = try detect(fileName: "config.xml", bytes: generic)
        XCTAssertEqual(text.mode, .text)
    }

    func testMachOHeaderRoutesToMachO() throws {
        let suggestion = try detect(fileName: "binary", bytes: EditorTestSupport.machOHeader())
        XCTAssertEqual(suggestion.mode, .machO)
        XCTAssertEqual(suggestion.reason, .machOHeader)
    }

    func testImageSignatureRoutesToImage() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: 16)
        let suggestion = try detect(fileName: "unknown.bin", bytes: png)
        XCTAssertEqual(suggestion.mode, .image)
        XCTAssertEqual(suggestion.reason, .imageHeader)
    }

    func testJSONExtensionAndContentRouting() throws {
        let byExtension = try detect(fileName: "settings.json", bytes: Data("{\"a\":1}".utf8))
        XCTAssertEqual(byExtension.mode, .json)
        XCTAssertEqual(byExtension.reason, .jsonExtension)

        let byContent = try detect(fileName: "payload", bytes: Data("[1,2,3]".utf8))
        XCTAssertEqual(byContent.mode, .json)
        XCTAssertEqual(byContent.reason, .jsonContent)

        // An extension alone never forces JSON when the bytes are not text.
        let binary = try detect(fileName: "broken.json", bytes: Data([0x00, 0x01, 0x02]))
        XCTAssertEqual(binary.mode, .hex)
    }

    func testValidUTF8RoutesToEditableText() throws {
        let suggestion = try detect(fileName: "notes.txt", bytes: Data("hello\nworld\n".utf8))
        XCTAssertEqual(suggestion.mode, .text)
        XCTAssertEqual(suggestion.reason, .utf8Text)
        XCTAssertTrue(suggestion.isEditableText)
        XCTAssertFalse(suggestion.isHeadOnly)
    }

    func testInvalidUTF8RoutesToHex() throws {
        let suggestion = try detect(fileName: "notes.txt", bytes: Data([0x68, 0x69, 0xFF, 0xFE, 0x41]))
        XCTAssertEqual(suggestion.mode, .hex)
        XCTAssertEqual(suggestion.reason, .binaryContent)
        XCTAssertFalse(suggestion.isEditableText)
    }

    func testOversizedFileIsHeadOnlyAndNotEditable() throws {
        let head = Data(repeating: 0x61, count: FileModeRouter.headByteCount)
        let suggestion = FileModeRouter.route(
            head: head,
            full: nil,
            fileName: "huge.log",
            fileSize: UInt64(FileModeRouter.fullInspectLimit + 1)
        )
        XCTAssertEqual(suggestion.mode, .text)
        XCTAssertEqual(suggestion.reason, .oversizedText)
        XCTAssertTrue(suggestion.isHeadOnly)
        XCTAssertFalse(suggestion.isEditableText)
    }

    func testEmptyFileRoutesToEditableText() throws {
        let suggestion = try detect(fileName: "empty.txt", bytes: Data())
        XCTAssertEqual(suggestion.mode, .text)
        XCTAssertEqual(suggestion.reason, .emptyFile)
        XCTAssertTrue(suggestion.isEditableText)
    }

    func testUnsupportedRootKeepsItsRealAccessError() {
        let missing = workspace.appendingPathComponent("no-such-directory/file.txt")
        XCTAssertThrowsError(try FileModeRouter().detect(at: missing)) { error in
            guard let editorError = error as? EditorError else {
                return XCTFail("Expected an EditorError, got \(error)")
            }
            guard case .fileNotFound = editorError else {
                return XCTFail("Expected .fileNotFound, got \(editorError)")
            }
        }
    }

    func testAbsolutePathOutsideDocumentsIsNotRedirected() throws {
        let outside = workspace.appendingPathComponent("outside.txt")
        try EditorTestSupport.write(Data("x".utf8), to: outside)

        let documentsRoot = workspace.appendingPathComponent("Documents", isDirectory: true)
        let service = DocumentFileService(rootURL: documentsRoot)
        let target = try EditorFileResolver(service: service).resolve(.absolutePath(outside.path))

        XCTAssertFalse(target.isInsideDocuments)
        XCTAssertEqual(target.url.standardizedFileURL.path, outside.standardizedFileURL.path)
        XCTAssertEqual(target.assetID, "editor-file:\(outside.standardizedFileURL.path)")
    }

    func testDocumentsPathIsNormalisedAndKeepsWorkspaceAsset() throws {
        let documentsRoot = workspace.appendingPathComponent("Documents", isDirectory: true)
        let service = DocumentFileService(rootURL: documentsRoot)
        let target = try EditorFileResolver(service: service).resolve(.documents(relativePath: "/a/b.txt"))
        XCTAssertTrue(target.isInsideDocuments)
        XCTAssertEqual(target.relativePath, "a/b.txt")
        XCTAssertEqual(target.assetID, Asset.documentFile(relativePath: "a/b.txt").id)
    }

    func testEscapingDocumentsPathIsRejectedNotRedirected() {
        let documentsRoot = workspace.appendingPathComponent("Documents", isDirectory: true)
        let service = DocumentFileService(rootURL: documentsRoot)
        XCTAssertThrowsError(
            try EditorFileResolver(service: service).resolve(.documents(relativePath: "../outside.txt"))
        )
    }
}
