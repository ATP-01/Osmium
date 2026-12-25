import Foundation
import XCTest
@testable import Osmium

/// JSON: strict parsing, real failure locations and a lossless formatter.
final class JSONDocumentTests: XCTestCase {
    func testParsesTypesAndKeepsNumberLiterals() throws {
        let document = try JSONParser.parse(text: "{\"a\":1,\"b\":1.50,\"c\":true,\"d\":null,\"e\":[1,2]}")
        guard case .object(let members) = document.root else {
            return XCTFail("Expected an object root")
        }
        XCTAssertEqual(members.map(\.key), ["a", "b", "c", "d", "e"])

        guard case .number(let integer) = members[0].value else {
            return XCTFail("Expected a number")
        }
        XCTAssertEqual(integer.literal, "1")
        XCTAssertTrue(integer.isIntegerLiteral)

        guard case .number(let real) = members[1].value else {
            return XCTFail("Expected a number")
        }
        XCTAssertEqual(real.literal, "1.50", "The source literal must survive parsing")
        XCTAssertFalse(real.isIntegerLiteral)
    }

    func testMalformedSourceReportsLineAndColumn() {
        XCTAssertThrowsError(try JSONParser.parse(text: "{\n  \"a\": 1,\n  \"b\" 2\n}")) { error in
            guard let parseError = error as? JSONParseError else {
                return XCTFail("Expected a JSONParseError, got \(error)")
            }
            guard let location = parseError.location else {
                return XCTFail("Expected a source location")
            }
            XCTAssertEqual(location.line, 3)
            XCTAssertGreaterThan(location.column, 1)
        }
    }

    func testTruncatedDocumentReportsRealFailure() {
        XCTAssertThrowsError(try JSONParser.parse(text: "{\"a\": [1, 2")) { error in
            guard let parseError = error as? JSONParseError else {
                return XCTFail("Expected a JSONParseError, got \(error)")
            }
            XCTAssertNotNil(parseError.errorDescription)
        }
    }

    func testTrailingCommaIsRejected() {
        XCTAssertThrowsError(try JSONParser.parse(text: "[1, 2, ]"))
        XCTAssertThrowsError(try JSONParser.parse(text: "{\"a\":1,}"))
    }

    func testLeadingZeroIsRejected() {
        XCTAssertThrowsError(try JSONParser.parse(text: "{\"a\":01}"))
    }

    func testDuplicateKeysAreLocatedNotCollapsed() throws {
        let document = try JSONParser.parse(text: "{\"a\":1,\"a\":2}")
        XCTAssertTrue(document.hasDuplicateKeys)

        guard case .object(let members) = document.root else {
            return XCTFail("Expected an object root")
        }
        XCTAssertEqual(members.count, 2, "A duplicate key must not be dropped")
        XCTAssertEqual(members.map(\.key), ["a", "a"])

        let issue = try XCTUnwrap(document.issues.first)
        XCTAssertEqual(issue.kind, .duplicateKey)
        XCTAssertEqual(issue.location.line, 1)
    }

    func testUnsafeNumberIsFlaggedAndLiteralPreserved() throws {
        let source = "{\"big\":123456789012345678901234567890}"
        let document = try JSONParser.parse(text: source)
        XCTAssertTrue(document.hasUnsafeNumbers)

        let formatted = JSONSerializer.serialize(document.root, pretty: false)
        XCTAssertEqual(formatted, source, "Formatting must not round an unsafe number")
    }

    func testFormatterPreservesOrderDuplicatesAndLiterals() throws {
        let source = "{\"z\":1,\"a\":2,\"z\":3,\"n\":1.50}"
        let document = try JSONParser.parse(text: source)
        let formatted = JSONSerializer.serialize(document.root, pretty: false)
        XCTAssertEqual(formatted, source)
    }

    func testPrettyFormatterKeepsSemantics() throws {
        let source = "{\"a\":[1,{\"b\":\"x\"}]}"
        let document = try JSONParser.parse(text: source)
        let pretty = JSONSerializer.serialize(document.root, pretty: true)
        XCTAssertTrue(pretty.contains("\n"))
        let reparsed = try JSONParser.parse(text: pretty)
        // Pretty printing moves member locations, which participate in JSONNode equality.
        XCTAssertEqual(JSONSerializer.serialize(reparsed.root, pretty: false), source)
    }

    func testStringEscapesRoundTrip() throws {
        let document = try JSONParser.parse(text: "\"a\\n\\u00e9\\ud83d\\ude00\"")
        guard case .string(let value) = document.root else {
            return XCTFail("Expected a string")
        }
        XCTAssertEqual(value, "a\n\u{00e9}\u{1F600}")
        XCTAssertEqual(JSONSerializer.serialize(document.root, pretty: false), "\"a\\né😀\"")
    }

    func testControlCharacterInStringIsRejected() {
        XCTAssertThrowsError(try JSONParser.parse(text: "\"a\u{0001}b\""))
    }

    func testTreeRowsLocateEveryPath() throws {
        let document = try JSONParser.parse(text: "{\"a\":{\"b\":[1]}}")
        let flattened = JSONParser.treeRows(for: document)
        XCTAssertFalse(flattened.isTruncated)
        XCTAssertEqual(
            flattened.rows.map(\.path),
            ["$", "$.a", "$.a.b", "$.a.b[0]"]
        )
    }

    func testTreeRowsAreCappedWithoutChangingTheSource() throws {
        let values = (0..<50).map(String.init).joined(separator: ",")
        let document = try JSONParser.parse(text: "[\(values)]")
        let flattened = JSONParser.treeRows(for: document, limit: 10)
        XCTAssertTrue(flattened.isTruncated)
        XCTAssertEqual(flattened.rows.count, 10)
        XCTAssertEqual(document.root.childCount, 50)
    }

    func testSizeLimitIsEnforced() {
        let oversized = String(repeating: "a", count: JSONParser.maxInputBytes + 1)
        XCTAssertThrowsError(try JSONParser.parse(text: oversized)) { error in
            guard case JSONParseError.sizeLimit = error else {
                return XCTFail("Expected .sizeLimit, got \(error)")
            }
        }
    }
}
