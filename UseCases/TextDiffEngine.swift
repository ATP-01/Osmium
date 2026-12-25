import CryptoKit
import Foundation

public enum TextDiffEngine {
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func diff(oldText: String?, newText: String) -> TextDiff {
        let newData = Data(newText.utf8)
        let afterHash = sha256Hex(newData)
        let afterBytes = Int64(newData.count)

        guard let oldText else {
            let newLines = splitLines(newText)
            let diffLines = newLines.enumerated().map { index, line in
                DiffLine(
                    id: index,
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: index + 1,
                    text: line
                )
            }
            return TextDiff(
                lines: diffLines,
                addedCount: diffLines.count,
                removedCount: 0,
                beforeHash: nil,
                afterHash: afterHash,
                beforeBytes: 0,
                afterBytes: afterBytes,
                isNewFile: true
            )
        }

        let oldData = Data(oldText.utf8)
        let beforeHash = sha256Hex(oldData)
        let beforeBytes = Int64(oldData.count)

        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)

        let rawOps = computeLineOps(oldLines: oldLines, newLines: newLines)
        var result: [DiffLine] = []
        result.reserveCapacity(rawOps.count)
        var added = 0
        var removed = 0
        var oldNum = 1
        var newNum = 1

        for (index, op) in rawOps.enumerated() {
            switch op {
            case .unchanged(let text):
                result.append(
                    DiffLine(id: index, kind: .unchanged, oldLineNumber: oldNum, newLineNumber: newNum, text: text)
                )
                oldNum += 1
                newNum += 1
            case .removed(let text):
                removed += 1
                result.append(
                    DiffLine(id: index, kind: .removed, oldLineNumber: oldNum, newLineNumber: nil, text: text)
                )
                oldNum += 1
            case .added(let text):
                added += 1
                result.append(
                    DiffLine(id: index, kind: .added, oldLineNumber: nil, newLineNumber: newNum, text: text)
                )
                newNum += 1
            }
        }

        return TextDiff(
            lines: result,
            addedCount: added,
            removedCount: removed,
            beforeHash: beforeHash,
            afterHash: afterHash,
            beforeBytes: beforeBytes,
            afterBytes: afterBytes,
            isNewFile: false
        )
    }

    private enum LineOp {
        case unchanged(String)
        case removed(String)
        case added(String)
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return text.components(separatedBy: "\n")
    }

    private static func computeLineOps(oldLines: [String], newLines: [String]) -> [LineOp] {
        let m = oldLines.count
        let n = newLines.count

        if m == 0 {
            return newLines.map { .added($0) }
        }
        if n == 0 {
            return oldLines.map { .removed($0) }
        }

        // Guard memory & time on very large files by falling back to prefix/suffix trim + block diff.
        var prefix = 0
        while prefix < m && prefix < n && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (m - prefix) && suffix < (n - prefix) &&
              oldLines[m - 1 - suffix] == newLines[n - 1 - suffix] {
            suffix += 1
        }

        var ops: [LineOp] = []
        for i in 0..<prefix {
            ops.append(.unchanged(oldLines[i]))
        }

        let midOld = Array(oldLines[prefix..<(m - suffix)])
        let midNew = Array(newLines[prefix..<(n - suffix)])

        if midOld.count * midNew.count > 250_000 {
            for line in midOld {
                ops.append(.removed(line))
            }
            for line in midNew {
                ops.append(.added(line))
            }
        } else {
            ops.append(contentsOf: lcsOps(oldLines: midOld, newLines: midNew))
        }

        for i in (m - suffix)..<m {
            ops.append(.unchanged(oldLines[i]))
        }

        return ops
    }

    private static func lcsOps(oldLines: [String], newLines: [String]) -> [LineOp] {
        let m = oldLines.count
        let n = newLines.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)

        if m > 0 && n > 0 {
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if oldLines[i] == newLines[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var ops: [LineOp] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if oldLines[i] == newLines[j] {
                ops.append(.unchanged(oldLines[i]))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.append(.removed(oldLines[i]))
                i += 1
            } else {
                ops.append(.added(newLines[j]))
                j += 1
            }
        }
        while i < m {
            ops.append(.removed(oldLines[i]))
            i += 1
        }
        while j < n {
            ops.append(.added(newLines[j]))
            j += 1
        }
        return ops
    }
}
