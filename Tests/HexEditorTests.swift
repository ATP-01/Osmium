import Foundation
import XCTest
@testable import Osmium

/// hex: read-only by default, equal-length enforcement, real in-place patch and a
/// failed commit that keeps the staged bytes.
final class HexEditorTests: XCTestCase {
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
    private func makeModel(fileName: String = "blob.bin", bytes: Data) throws -> (HexEditorModel, URL) {
        let url = documents.appendingPathComponent(fileName)
        try EditorTestSupport.write(bytes, to: url)
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: fileName))
        return (HexEditorModel(target: target, services: services), url)
    }

    @MainActor
    func testReadOnlyByDefaultAndStagingIsRefused() async throws {
        let (model, _) = try makeModel(bytes: Data([0x00, 0x01, 0x02, 0x03]))
        await model.load()

        XCTAssertTrue(model.isReadOnly)
        XCTAssertFalse(model.controller.isDirty)

        let message = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 1)
        XCTAssertNotNil(message, "Staging must be refused while read-only")
        XCTAssertEqual(model.pendingEditCount, 0)
        XCTAssertFalse(model.controller.isDirty)
    }

    @MainActor
    func testEqualLengthIsEnforced() async throws {
        let (model, _) = try makeModel(bytes: Data(repeating: 0x11, count: 16))
        await model.load()
        model.enableEditing()

        // Too few bytes for the requested length.
        var message = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 2)
        XCTAssertNotNil(message)
        XCTAssertEqual(model.pendingEditCount, 0)

        // Too many bytes for the requested length.
        message = await model.stageOverwrite(offset: 0, hexInput: "FFFF", byteCount: 1)
        XCTAssertNotNil(message)
        XCTAssertEqual(model.pendingEditCount, 0)

        // Non-hex input.
        message = await model.stageOverwrite(offset: 0, hexInput: "ZZ", byteCount: 1)
        XCTAssertNotNil(message)
        XCTAssertEqual(model.pendingEditCount, 0)

        // Exactly the requested length is accepted.
        message = await model.stageOverwrite(offset: 0, hexInput: "FFFE", byteCount: 2)
        XCTAssertNil(message)
        XCTAssertEqual(model.pendingEditCount, 2)
        XCTAssertTrue(model.controller.isDirty)
    }

    @MainActor
    func testOutOfRangeOverwriteIsRefused() async throws {
        let (model, _) = try makeModel(bytes: Data(repeating: 0x00, count: 4))
        await model.load()
        model.enableEditing()

        let message = await model.stageOverwrite(offset: 3, hexInput: "AABB", byteCount: 2)
        XCTAssertNotNil(message, "A run that would grow the file must be refused")
        XCTAssertEqual(model.pendingEditCount, 0)
    }

    @MainActor
    func testStagedBytesAppearBeforeApplyAndFileIsUntouched() async throws {
        let original = Data([0x01, 0x02, 0x03, 0x04])
        let (model, url) = try makeModel(bytes: original)
        await model.load()
        model.enableEditing()

        let staged = await model.stageOverwrite(offset: 1, hexInput: "FF", byteCount: 1)
        XCTAssertNil(staged)
        XCTAssertEqual(model.rows.first?.bytes, [0x01, 0xFF, 0x03, 0x04])
        XCTAssertEqual(model.rows.first?.originalBytes, [0x01, 0x02, 0x03, 0x04])
        XCTAssertTrue(model.rows.first?.isChanged == true)

        let onDisk = try Data(contentsOf: url)
        XCTAssertEqual(onDisk, original, "A staged edit must not touch the file")

        let plan = await model.pendingPlan()
        XCTAssertEqual(plan?.totalChangedBytes, 1)
        XCTAssertEqual(plan?.runs.count, 1)
        XCTAssertEqual(plan?.runs.first?.offset, 1)
    }

    @MainActor
    func testApplyWritesInPlaceAndVerifies() async throws {
        let (model, url) = try makeModel(bytes: Data([0x01, 0x02, 0x03, 0x04]))
        await model.load()
        model.enableEditing()
        let staged = await model.stageOverwrite(offset: 2, hexInput: "AABB", byteCount: 2)
        XCTAssertNil(staged)

        await model.apply()
        XCTAssertNil(model.controller.failureMessage)
        XCTAssertNotNil(model.controller.successMessage)
        XCTAssertFalse(model.controller.isDirty)

        let written = try Data(contentsOf: url)
        XCTAssertEqual(written, Data([0x01, 0x02, 0xAA, 0xBB]))
        XCTAssertEqual(written.count, 4, "The patch must never change the file length")
        XCTAssertEqual(model.pendingEditCount, 0)
    }

    @MainActor
    func testStagingTheOriginalByteAgainClearsTheEdit() async throws {
        let (model, _) = try makeModel(bytes: Data([0x01, 0x02]))
        await model.load()
        model.enableEditing()

        let firstStage = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 1)
        XCTAssertNil(firstStage)
        XCTAssertEqual(model.pendingEditCount, 1)

        let secondStage = await model.stageOverwrite(offset: 0, hexInput: "01", byteCount: 1)
        XCTAssertNil(secondStage)
        XCTAssertEqual(model.pendingEditCount, 0)
        XCTAssertFalse(model.controller.isDirty)
    }

    @MainActor
    func testDiscardDropsStagedBytesWithoutWriting() async throws {
        let original = Data([0x01, 0x02, 0x03])
        let (model, url) = try makeModel(bytes: original)
        await model.load()
        model.enableEditing()
        let staged = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 1)
        XCTAssertNil(staged)

        await model.discard()
        XCTAssertEqual(model.pendingEditCount, 0)
        XCTAssertFalse(model.controller.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor
    func testDirtyEditModeCannotBeDisabledSilently() async throws {
        let (model, _) = try makeModel(bytes: Data([0x01, 0x02, 0x03]))
        await model.load()
        model.enableEditing()
        let staged = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 1)
        XCTAssertNil(staged)

        await model.disableEditing()

        XCTAssertTrue(model.isEditingEnabled)
        XCTAssertEqual(model.pendingEditCount, 1)
        XCTAssertTrue(model.controller.isDirty)
    }

    @MainActor
    func testFailedCommitKeepsTheDraftAndReportsTheRealReason() async throws {
        let original = Data([0x01, 0x02, 0x03, 0x04])
        let (model, url) = try makeModel(bytes: original)
        await model.load()
        model.enableEditing()
        let staged = await model.stageOverwrite(offset: 0, hexInput: "FF", byteCount: 1)
        XCTAssertNil(staged)

        // Change the file underneath the session so the generation check refuses the write.
        try EditorTestSupport.write(Data([0x09, 0x09, 0x09, 0x09]), to: url)
        let baselineBefore = model.controller.appliedCount

        await model.apply()

        XCTAssertNotNil(model.controller.failureMessage)
        XCTAssertTrue(model.controller.isDirty, "A failed commit must keep the draft")
        XCTAssertTrue(model.controller.canApply, "Retry must stay available")
        XCTAssertNil(model.controller.successMessage)
        XCTAssertEqual(model.controller.appliedCount, baselineBefore)
        XCTAssertEqual(model.pendingEditCount, 1)
        XCTAssertEqual(try Data(contentsOf: url), Data([0x09, 0x09, 0x09, 0x09]))
    }

    @MainActor
    func testSearchFindsBytesAndText() async throws {
        let bytes = Data([0x00, 0x01]) + Data("needle".utf8) + Data([0x02])
        let (model, _) = try makeModel(bytes: bytes)
        await model.load()

        model.searchIsHex = true
        model.searchText = "6e6565646c65"
        await model.search()
        XCTAssertEqual(model.lastSearchOffset, 2)

        model.resetSearch()
        model.searchIsHex = false
        model.searchText = "needle"
        await model.search()
        XCTAssertEqual(model.lastSearchOffset, 2)

        model.resetSearch()
        model.searchText = "absent"
        await model.search()
        XCTAssertNil(model.lastSearchOffset)
        XCTAssertNotNil(model.searchMessage)
    }

    @MainActor
    func testSearchRunRestartsFromBeginningAndJumpMessageIsSeparate() async throws {
        let bytes = Data("needle".utf8) + Data([0x00]) + Data("needle".utf8)
        let (model, _) = try makeModel(bytes: bytes)
        await model.load()

        model.searchIsHex = false
        model.searchText = "needle"
        await model.search(from: 0)
        XCTAssertEqual(model.lastSearchOffset, 0)

        await model.search(from: (model.lastSearchOffset ?? 0) + 1)
        XCTAssertEqual(model.lastSearchOffset, 7)

        // A fresh run starts over instead of continuing past the last match.
        await model.search()
        XCTAssertEqual(model.lastSearchOffset, 0)

        let searchMessageBeforeJump = model.searchMessage
        model.jump(toOffset: "not-an-offset")
        XCTAssertNotNil(model.jumpMessage, "Jump errors belong beside the jump field")
        XCTAssertEqual(model.searchMessage, searchMessageBeforeJump)
    }

    @MainActor
    func testRowWidthIsClampedToTheSupportedRange() async throws {
        let (model, _) = try makeModel(bytes: Data(repeating: 0, count: 128))
        await model.load()

        model.setBytesPerRow(1)
        XCTAssertEqual(model.bytesPerRow, HexEditorModel.minBytesPerRow)

        model.setBytesPerRow(64)
        XCTAssertEqual(model.bytesPerRow, HexEditorModel.maxBytesPerRow)

        model.setBytesPerRow(8)
        XCTAssertEqual(model.bytesPerRow, 8)
    }

    @MainActor
    func testReadWindowReturnsEffectiveAndOriginalBytes() async throws {
        let url = documents.appendingPathComponent("window.bin")
        try EditorTestSupport.write(Data([0x01, 0x02, 0x03, 0x04, 0x05]), to: url)
        let session = try HexDocumentSession(url: url, patcher: services.bytePatch)
        try await session.stageByteOverwrite(at: 1, hexInput: "FF", byteCount: 1)

        let window = try await session.readWindow(offset: 0, length: 5)
        XCTAssertEqual(window.original, [0x01, 0x02, 0x03, 0x04, 0x05])
        XCTAssertEqual(window.effective, [0x01, 0xFF, 0x03, 0x04, 0x05])
        let pending = await session.pendingEditOffsets()
        XCTAssertEqual(pending, [1])
    }

    @MainActor
    func testReadWindowRejectsAnOutOfRangeRequest() async throws {
        let url = documents.appendingPathComponent("small.bin")
        try EditorTestSupport.write(Data([0x01, 0x02]), to: url)
        let session = try HexDocumentSession(url: url, patcher: services.bytePatch)
        do {
            _ = try await session.readWindow(offset: 1, length: 4)
            XCTFail("Expected an out-of-range failure")
        } catch let error as EditorError {
            guard case .outOfRange = error else {
                return XCTFail("Expected .outOfRange, got \(error)")
            }
        }
    }

    func testPatchAboveBackupCapIsRefusedInsteadOfFakingHistory() async throws {
        let url = documents.appendingPathComponent("huge.bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        // Sparse file just above the 64 MiB whole-file backup cap.
        try handle.truncate(atOffset: UInt64(DocumentCodec.maxSerializedBytes) + 1)
        try handle.close()

        let generation = try POSIXFileIO.captureGeneration(at: url)
        let plan = BytePatchPlan(
            expectedGeneration: generation,
            runs: [BytePatchRun(offset: 0, data: Data([0xFF]))],
            totalChangedBytes: 1
        )
        do {
            _ = try await services.bytePatch.applyPatch(
                to: url,
                plan: plan,
                journalBridge: services.journalBridge
            )
            XCTFail("patch above the backup cap must be refused")
        } catch EditorError.sizeLimitExceeded {
            // Expected: no existed=false version record is written.
        }
        let reread = try FileHandle(forReadingFrom: url).read(upToCount: 1) ?? Data()
        XCTAssertEqual(reread, Data([0x00]), "refused patch must not mutate the file")
    }
}
