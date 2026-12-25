import Foundation
import XCTest
@testable import Osmium

/// property list: real decode, typed edits, read-only reasons and format-preserving save.
final class PlistEditorTests: XCTestCase {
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
    private func makeTarget(fileName: String, data: Data) throws -> EditorFileTarget {
        let url = documents.appendingPathComponent(fileName)
        try EditorTestSupport.write(data, to: url)
        return try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: fileName))
    }

    private func xmlPlist(_ xml: String) -> Data {
        Data(xml.utf8)
    }

    @MainActor
    func testMalformedPlistStaysReadOnlyWithTheRealReason() async throws {
        let target = try makeTarget(
            fileName: "broken.plist",
            data: xmlPlist("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>a</key>")
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        XCTAssertNil(model.snapshot)
        XCTAssertNotNil(model.loadFailure)
        XCTAssertTrue(model.loadFailure?.contains("property list") == true, model.loadFailure ?? "")
        XCTAssertFalse(model.canEdit)
    }

    @MainActor
    func testTruncatedPlistIsNeverOverwritten() async throws {
        let original = xmlPlist("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>a</key><string>1</string>")
        let target = try makeTarget(
            fileName: "truncated.plist",
            data: original
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        XCTAssertNil(model.snapshot)
        XCTAssertNotNil(model.loadFailure)

        let before = try Data(contentsOf: target.url)
        XCTAssertEqual(before, original, "The truncated source must be left untouched")
        let source = try XCTUnwrap(String(data: before, encoding: .utf8))
        XCTAssertTrue(source.hasSuffix("<string>1</string>"), "The truncated source must be left untouched")
    }

    @MainActor
    func testScalarRootIsReadOnly() async throws {
        let target = try makeTarget(
            fileName: "scalar.plist",
            data: xmlPlist("<?xml version=\"1.0\"?><plist version=\"1.0\"><string>hello</string></plist>")
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        XCTAssertNotNil(model.snapshot)
        XCTAssertTrue(model.isReadOnly)
        XCTAssertFalse(model.canEdit)
        XCTAssertNotNil(model.readOnlyReason)
    }

    @MainActor
    func testTypedTreeEditsAndFormatPreservingSave() async throws {
        let target = try makeTarget(
            fileName: "config.plist",
            data: xmlPlist("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>flag</key><false/>
                <key>items</key>
                <array><string>a</string></array>
            </dict>
            </plist>
            """)
        )

        let model = PlistEditorModel(target: target, services: services)
        await model.load()
        XCTAssertFalse(model.isReadOnly)
        XCTAssertEqual(model.formatName, "XML")

        model.toggleBoolean(at: [.key("flag")], current: false)
        model.appendArrayItem(parentPath: [.key("items")], value: .string("b"))
        model.addDictionaryChild(parentPath: [], key: "count", value: .integer(3))
        XCTAssertTrue(model.controller.isDirty)

        await model.apply()
        XCTAssertFalse(model.controller.isDirty)
        XCTAssertNil(model.controller.failureMessage)
        XCTAssertNotNil(model.controller.successMessage)

        let reread = try services.documentCodec.loadPlist(at: target.url)
        guard case .dictionary(let dict) = reread.root else {
            return XCTFail("Expected a dictionary root after save")
        }
        XCTAssertEqual(dict["flag"], .boolean(true))
        XCTAssertEqual(dict["count"], .integer(3))
        XCTAssertEqual(dict["items"], .array([.string("a"), .string("b")]))
        XCTAssertEqual(reread.format, .xml, "The XML format must be preserved")
    }

    @MainActor
    func testRenameKeyRejectsDuplicatesAndKeepsTheDraft() async throws {
        let target = try makeTarget(
            fileName: "rename.plist",
            data: xmlPlist("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>a</key><string>1</string><key>b</key><string>2</string></dict></plist>
            """)
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        model.renameKey(parentPath: [], oldKey: "a", newKey: "b")
        XCTAssertNotNil(model.lastEditFailure, "A duplicate key must be refused")
        XCTAssertFalse(model.controller.isDirty, "A refused edit must not dirty the draft")

        model.renameKey(parentPath: [], oldKey: "a", newKey: "c")
        XCTAssertNil(model.lastEditFailure)
        XCTAssertTrue(model.controller.isDirty)

        guard case .dictionary(let dict)? = model.draftRoot else {
            return XCTFail("Expected a dictionary draft")
        }
        XCTAssertNil(dict["a"])
        XCTAssertEqual(dict["c"], .string("1"))
    }

    @MainActor
    func testRemoveAndArrayReorder() async throws {
        let target = try makeTarget(
            fileName: "array.plist",
            data: xmlPlist("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>list</key><array><string>x</string><string>y</string><string>z</string></array></dict></plist>
            """)
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        model.moveArrayItem(parentPath: [.key("list")], from: 2, to: 0)
        model.remove(at: [.key("list"), .index(1)])

        guard case .dictionary(let dict)? = model.draftRoot,
              case .array(let items)? = dict["list"]
        else {
            return XCTFail("Expected an array draft")
        }
        XCTAssertEqual(items, [.string("z"), .string("y")])
    }

    @MainActor
    func testRecursiveSearchIsCappedAtFiveHundred() async throws {
        let entries = (0..<600)
            .map { "<key>key\($0)</key><string>value\($0)</string>" }
            .joined()
        let target = try makeTarget(
            fileName: "wide.plist",
            data: xmlPlist("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\(entries)</dict></plist>")
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        model.searchQuery = "value"
        model.runSearch()

        let result = try XCTUnwrap(model.searchResult)
        XCTAssertTrue(result.isLimited)
        XCTAssertEqual(result.matches.count, PlistEditorModel.maxSearchMatches)
        XCTAssertTrue(model.searchMessage?.isEmpty == false)
    }

    @MainActor
    func testSearchMatchesKeysAndValues() async throws {
        let target = try makeTarget(
            fileName: "search.plist",
            data: xmlPlist("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>Alpha</key><string>beta</string><key>Gamma</key><string>beta</string></dict></plist>
            """)
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        model.searchQuery = "alpha"
        model.runSearch()
        XCTAssertEqual(model.searchResult?.matches.count, 1)

        model.searchQuery = "beta"
        model.runSearch()
        XCTAssertEqual(model.searchResult?.matches.count, 2)
    }

    @MainActor
    func testBinaryPlistRoundTripsAsBinary() async throws {
        let encoded = try PropertyListSerialization.data(
            fromPropertyList: ["k": "v"],
            format: .binary,
            options: 0
        )
        let target = try makeTarget(fileName: "binary.plist", data: encoded)

        let model = PlistEditorModel(target: target, services: services)
        await model.load()
        XCTAssertEqual(model.formatName, "Binary")

        model.setValue(.string("changed"), at: [.key("k")])
        await model.apply()
        XCTAssertNil(model.controller.failureMessage)

        let reread = try services.documentCodec.loadPlist(at: target.url)
        XCTAssertEqual(reread.format, .binary)
        XCTAssertEqual(reread.root, .dictionary(["k": .string("changed")]))
    }

    @MainActor
    func testValueDraftRejectsRealInvalidInput() {
        XCTAssertThrowsError(try PlistValueDraft(kind: .integer, text: "1.5").makeValue())
        XCTAssertThrowsError(try PlistValueDraft(kind: .real, text: "abc").makeValue())
        XCTAssertThrowsError(try PlistValueDraft(kind: .date, text: "yesterday").makeValue())
        XCTAssertThrowsError(try PlistValueDraft(kind: .data, text: "ABC").makeValue())
        XCTAssertThrowsError(try PlistValueDraft(kind: .data, text: "ZZ").makeValue())

        XCTAssertEqual(try PlistValueDraft(kind: .integer, text: "42").makeValue(), .integer(42))
        XCTAssertEqual(try PlistValueDraft(kind: .boolean, booleanValue: true).makeValue(), .boolean(true))
        XCTAssertEqual(try PlistValueDraft(kind: .data, text: "0a0B").makeValue(), .data(Data([0x0A, 0x0B])))
    }

    @MainActor
    func testUnsignedIntegerSurvivesRoundTrip() throws {
        let parsed = try XCTUnwrap(DocumentCodec.parsePlistInteger("18446744073709551615"))
        XCTAssertEqual(parsed, .unsignedInteger(UInt64.max))
        let encoded = try services.documentCodec.encodePlist(
            .dictionary(["big": parsed]),
            format: .xml
        )
        let decoded = try services.documentCodec.decodePlist(from: encoded)
        XCTAssertEqual(decoded.root, .dictionary(["big": .unsignedInteger(UInt64.max)]))
    }

    @MainActor
    func testAddDictionaryChildRefusesToOverwriteExistingKey() async throws {
        let target = try makeTarget(
            fileName: "add-child.plist",
            data: xmlPlist("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>a</key><string>1</string></dict></plist>
            """)
        )
        let model = PlistEditorModel(target: target, services: services)
        await model.load()

        model.addDictionaryChild(parentPath: [], key: "a", value: .string("overwritten"))
        XCTAssertNotNil(model.lastEditFailure, "A duplicate key must be refused, not overwritten")
        XCTAssertFalse(model.controller.isDirty, "A refused add must not dirty the draft")
        guard case .dictionary(let dict)? = model.draftRoot else {
            return XCTFail("Expected a dictionary draft")
        }
        XCTAssertEqual(dict["a"], .string("1"))

        model.addDictionaryChild(parentPath: [], key: "b", value: .string("2"))
        XCTAssertNil(model.lastEditFailure)
        XCTAssertTrue(model.controller.isDirty)
    }
}
