import Foundation
import XCTest
@testable import Osmium

/// text: encoding/line-ending preservation, the 4,000,000-byte editable limit and a
/// verified Apply.
final class TextEditorTests: XCTestCase {
    private var workspace: URL!
    private var paths: StoragePaths!
    private var services: EditorEngineServices!
    private var documents: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let made = try EditorTestSupport.makeWorkspace()
        workspace = made.root
        paths = made.paths
        services = EditorTestSupport.makeServices(paths: made.paths)
        documents = workspace.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        workspace = nil
        paths = nil
        services = nil
        documents = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func makeModel(fileName: String, bytes: Data) throws -> (TextEditorModel, URL) {
        let url = documents.appendingPathComponent(fileName)
        try EditorTestSupport.write(bytes, to: url)
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: fileName))
        return (TextEditorModel(target: target, services: services), url)
    }

    @MainActor
    func testLoadsUTF8AndKeepsLineEndingsOnSave() async throws {
        let (model, url) = try makeModel(fileName: "notes.txt", bytes: Data("a\r\nb\r\n".utf8))
        await model.load()

        XCTAssertNil(model.loadFailure)
        XCTAssertFalse(model.isReadOnly)
        XCTAssertEqual(model.draftText, "a\nb\n", "CRLF is normalised for editing")
        XCTAssertEqual(model.lineEndingDescription, "CRLF")

        model.setDraft("a\nb\nc\n")
        XCTAssertTrue(model.controller.isDirty)

        await model.apply()
        XCTAssertNil(model.controller.failureMessage)
        XCTAssertFalse(model.controller.isDirty)

        let written = try Data(contentsOf: url)
        XCTAssertEqual(written, Data("a\r\nb\r\nc\r\n".utf8), "The original line ending must survive")
    }

    @MainActor
    func testBOMIsPreserved() async throws {
        let original = Data([0xEF, 0xBB, 0xBF]) + Data("x".utf8)
        let (model, url) = try makeModel(fileName: "bom.txt", bytes: original)
        await model.load()

        XCTAssertTrue(model.encodingDescription.contains("BOM"))
        model.setDraft("y")
        await model.apply()

        let written = try Data(contentsOf: url)
        XCTAssertEqual(written.prefix(3), Data([0xEF, 0xBB, 0xBF]))
        XCTAssertEqual(written.dropFirst(3), Data("y".utf8))
    }

    @MainActor
    func testNonUTF8FileIsReadOnlyWithAReason() async throws {
        let (model, _) = try makeModel(fileName: "utf16.txt", bytes: Data([0xFF, 0xFE, 0x61, 0x00]))
        await model.load()

        XCTAssertNotNil(model.document)
        XCTAssertTrue(model.isReadOnly)
        XCTAssertNotNil(model.readOnlyReason)
        XCTAssertFalse(model.controller.canApply)
    }

    @MainActor
    func testOversizedFileIsReadOnly() async throws {
        let limit = Int(TextEditorModel.maxEditableBytes)
        let (model, _) = try makeModel(
            fileName: "huge.txt",
            bytes: Data(repeating: 0x61, count: limit + 1)
        )
        await model.load()

        XCTAssertTrue(model.isReadOnly)
        XCTAssertNotNil(model.readOnlyReason)
    }

    @MainActor
    func testDraftIsNotWrittenUntilApply() async throws {
        let original = Data("original".utf8)
        let (model, url) = try makeModel(fileName: "draft.txt", bytes: original)
        await model.load()

        model.setDraft("changed")
        XCTAssertTrue(model.controller.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), original)

        await model.discard()
        XCTAssertFalse(model.controller.isDirty)
        XCTAssertEqual(model.draftText, "original")
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor
    func testApplyVerifiesByRereading() async throws {
        let (model, url) = try makeModel(fileName: "verify.txt", bytes: Data("one".utf8))
        await model.load()
        model.setDraft("two")

        await model.apply()
        XCTAssertNil(model.controller.failureMessage)
        XCTAssertNotNil(model.controller.successMessage)
        XCTAssertEqual(model.draftText, "two")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "two")
    }

    @MainActor
    func testFailedApplyKeepsTheDraft() async throws {
        let (model, url) = try makeModel(fileName: "conflict.txt", bytes: Data("base".utf8))
        await model.load()
        model.setDraft("mine")

        // Change the file underneath the page so the generation check refuses the write.
        try EditorTestSupport.write(Data("theirs".utf8), to: url)

        await model.apply()
        XCTAssertNotNil(model.controller.failureMessage)
        XCTAssertTrue(model.controller.isDirty)
        XCTAssertEqual(model.draftText, "mine")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "theirs")
    }

    @MainActor
    func testBinaryContentIsNotOpenedAsText() async throws {
        let (model, _) = try makeModel(fileName: "binary.txt", bytes: Data([0x00, 0x01, 0x02]))
        await model.load()

        XCTAssertNil(model.document)
        XCTAssertNotNil(model.loadFailure)
    }

    func testInPlaceWritePreservesInodeAndMode() throws {
        let url = documents.appendingPathComponent("inplace.txt")
        try EditorTestSupport.write(Data("before".utf8), to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640],
            ofItemAtPath: url.path
        )
        let before = try FileManager.default.attributesOfItem(atPath: url.path)

        var mutated = false
        try services.journalBridge.writeInPlace(
            Data("after-longer".utf8),
            to: url,
            expectedGeneration: nil,
            mutated: &mutated
        )

        XCTAssertTrue(mutated)
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(
            before[.systemFileNumber] as? NSNumber,
            after[.systemFileNumber] as? NSNumber,
            "in-place write must keep the same inode"
        )
        XCTAssertEqual(
            (after[.posixPermissions] as? NSNumber)?.intValue,
            0o640,
            "in-place write must keep the file mode"
        )
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "after-longer")
    }

    @MainActor
    func testLineIndexCountsRealLines() {
        let index = TextLineIndex(text: "a\nb\nc")
        XCTAssertEqual(index.lineCount, 3)
        XCTAssertEqual(index.lineNumber(containingUTF16Offset: 0), 0)
        XCTAssertEqual(index.lineNumber(containingUTF16Offset: 2), 1)
        XCTAssertEqual(index.lineNumber(containingUTF16Offset: 4), 2)
    }
}
