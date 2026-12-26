import Foundation
import XCTest
@testable import Osmium

final class SystemLogFileTests: XCTestCase {
    private func makeLog(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-log-test-\(UUID().uuidString).log")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testMissingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-log-missing-\(UUID().uuidString).log")
        let scan = SystemLogFile.tailScan(url: url, lineCap: 10)
        XCTAssertFalse(scan.exists)
        XCTAssertEqual(scan.totalLines, 0)
    }

    func testEmptyAndNoTrailingNewline() throws {
        let empty = SystemLogFile.tailScan(
            url: try makeLog(""), lineCap: 10)
        XCTAssertTrue(empty.exists)
        XCTAssertEqual(empty.totalLines, 0)
        XCTAssertEqual(empty.renderedLines, 0)

        let partial = SystemLogFile.tailScan(
            url: try makeLog("one\ntwo"), lineCap: 10)
        XCTAssertEqual(partial.totalLines, 2)
        XCTAssertEqual(partial.text, "one\ntwo")
    }

    func testLineCapKeepsTailAndCountsAll() throws {
        let body = (1...5000).map { "line \($0)" }
            .joined(separator: "\n") + "\n"
        let scan = SystemLogFile.tailScan(
            url: try makeLog(body), lineCap: 3000)
        XCTAssertEqual(scan.totalLines, 5000)
        XCTAssertEqual(scan.renderedLines, 3000)
        XCTAssertTrue(scan.text.hasPrefix("line 2001\n"))
        XCTAssertTrue(scan.text.hasSuffix("line 5000"))
        XCTAssertFalse(scan.byteTruncated)
    }

    func testByteCapDropsPartialLineAndRecounts() throws {
        // One enormous first line, then short lines: the byte cap
        // must drop the partial line and recount, not render a
        // split UTF-8 scalar or stale line counts.
        let huge = String(repeating: "蛙", count: 4000)
        let body = huge + "\n" + (1...50).map { "tail \($0)" }
            .joined(separator: "\n") + "\n"
        let scan = SystemLogFile.tailScan(
            url: try makeLog(body), lineCap: 3000, byteCap: 1024)
        XCTAssertTrue(scan.byteTruncated)
        XCTAssertEqual(scan.totalLines, 51)
        XCTAssertFalse(scan.text.contains("蛙"))
        XCTAssertFalse(scan.text.contains("\u{FFFD}"))
        XCTAssertTrue(scan.text.hasSuffix("tail 50"))
        XCTAssertEqual(
            scan.renderedLines,
            scan.text.split(separator: "\n").count)
    }

    func testClearStartsFreshSegmentAndAppendIsAppendOnly() throws {
        let url = try makeLog("old line\n")
        XCTAssertTrue(SystemLogFile.clear(at: url))
        var scan = SystemLogFile.tailScan(url: url, lineCap: 10)
        XCTAssertEqual(scan.totalLines, 1)
        XCTAssertTrue(scan.text.contains("session start"))
        XCTAssertFalse(scan.text.contains("old line"))

        XCTAssertTrue(SystemLogFile.append(
            Data("[hotd0g] grant x\n".utf8), to: url))
        scan = SystemLogFile.tailScan(url: url, lineCap: 10)
        XCTAssertEqual(scan.totalLines, 2)
        XCTAssertTrue(scan.text.hasSuffix("[hotd0g] grant x"))
    }
}
