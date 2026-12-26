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

    func testByteCapSingleEnormousLineRendersNoPartialLine() throws {
        // No newline anywhere near the byte-cap window: the scan
        // must not render the window (or the post-drop remainder)
        // as "last 1 of 1", nor split a UTF-8 scalar.
        let body = String(repeating: "蛙", count: 4000)
        let scan = SystemLogFile.tailScan(
            url: try makeLog(body), lineCap: 3000, byteCap: 1024)
        XCTAssertTrue(scan.exists)
        XCTAssertTrue(scan.byteTruncated)
        XCTAssertEqual(scan.totalLines, 1)
        XCTAssertEqual(scan.renderedLines, 0)
        XCTAssertEqual(scan.text, "")
    }

    func testByteCapEnormousLineThenTailLines() throws {
        // After the dropped enormous line ends, following lines
        // render normally.
        let body = String(repeating: "x", count: 5000)
            + "\nlast one\n"
        let scan = SystemLogFile.tailScan(
            url: try makeLog(body), lineCap: 3000, byteCap: 1024)
        XCTAssertTrue(scan.byteTruncated)
        XCTAssertEqual(scan.totalLines, 2)
        XCTAssertEqual(scan.text, "last one")
        XCTAssertEqual(scan.renderedLines, 1)
    }

    func testByteCapAcrossChunksRecountsIncrementally() throws {
        // >1MiB across several 256KiB read chunks with a small
        // byte cap: the incremental recount must stay exact
        // chunk after chunk, not just within one chunk.
        let pad = String(repeating: "x", count: 50)
        let body = (1...20000).map { "line \($0) \(pad)" }
            .joined(separator: "\n") + "\n"
        let scan = SystemLogFile.tailScan(
            url: try makeLog(body), lineCap: 3000, byteCap: 4096)
        XCTAssertTrue(scan.byteTruncated)
        XCTAssertEqual(scan.totalLines, 20000)
        XCTAssertEqual(scan.renderedLines, 66)
        XCTAssertTrue(scan.text.hasPrefix("line 19935 "))
        XCTAssertTrue(scan.text.hasSuffix("line 20000 \(pad)"))
        XCTAssertEqual(
            scan.renderedLines,
            scan.text.split(separator: "\n").count)
    }

    func testUnreadableExistingPathReportsReadFailed() throws {
        // A directory at the log path exists but cannot be read as
        // a log: exists + readFailed, never missing/empty.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-log-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let scan = SystemLogFile.tailScan(url: url, lineCap: 10)
        XCTAssertTrue(scan.exists)
        XCTAssertTrue(scan.readFailed)
    }

    func testClearStartsFreshSegmentAndAppendIsAppendOnly() throws {
        let url = try makeLog("old line\n")
        // isSessionLog: false — a temp file must not latch the
        // process-global session-header flag for other tests.
        XCTAssertTrue(SystemLogFile.clear(at: url, isSessionLog: false))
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
