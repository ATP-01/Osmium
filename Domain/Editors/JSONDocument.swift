//
//  JSONDocument.swift
//  Osmium
//
//  Strict RFC 8259 parser for the JSON viewer/editor.
//
//  `JSONSerialization` silently collapses duplicate object keys and rounds numbers
//  through `Double`, so it cannot back a viewer that has to locate a real failure or a
//  formatter that must not lose data. This parser keeps member order, keeps duplicate
//  keys, keeps every number as its verbatim source literal, and reports the byte offset,
//  line and column of each failure.
//

import Foundation

public struct JSONLocation: Sendable, Equatable, Hashable {
    public let offset: Int
    public let line: Int
    public let column: Int

    public init(offset: Int, line: Int, column: Int) {
        self.offset = offset
        self.line = line
        self.column = column
    }

    public var displayText: String {
        "line \(line), column \(column)"
    }
}

public enum JSONParseError: Error, Sendable, Equatable, LocalizedError {
    case syntax(String, JSONLocation)
    case depthLimit(Int)
    case sizeLimit(limit: Int, actual: Int)
    case notUTF8

    public var errorDescription: String? {
        switch self {
        case .syntax(let message, let location):
            return "\(message) (\(location.displayText))."
        case .depthLimit(let limit):
            return "JSON nesting exceeds the supported depth of \(limit)."
        case .sizeLimit(let limit, let actual):
            return "JSON source is \(actual) bytes, above the \(limit)-byte editable limit."
        case .notUTF8:
            return "JSON source is not valid UTF-8 text."
        }
    }

    public var location: JSONLocation? {
        if case .syntax(_, let location) = self { return location }
        return nil
    }
}

/// A JSON number kept as its verbatim source literal so formatting never re-renders a
/// value that `Double` cannot represent exactly.
public struct JSONNumber: Sendable, Equatable, Hashable {
    public let literal: String
    public let doubleValue: Double
    public let significantDigits: Int
    public let isIntegerLiteral: Bool

    public init(literal: String, doubleValue: Double, significantDigits: Int, isIntegerLiteral: Bool) {
        self.literal = literal
        self.doubleValue = doubleValue
        self.significantDigits = significantDigits
        self.isIntegerLiteral = isIntegerLiteral
    }

    /// `false` when a `Double` round-trip cannot represent this literal exactly.
    public var isSafeForDouble: Bool {
        doubleValue.isFinite && significantDigits <= 15
    }
}

public struct JSONMember: Sendable, Equatable, Hashable, Identifiable {
    public let id: Int
    public let key: String
    public let value: JSONNode
    public let location: JSONLocation

    public init(id: Int, key: String, value: JSONNode, location: JSONLocation) {
        self.id = id
        self.key = key
        self.value = value
        self.location = location
    }
}

public indirect enum JSONNode: Sendable, Equatable, Hashable {
    case null
    case boolean(Bool)
    case number(JSONNumber)
    case string(String)
    case array([JSONNode])
    case object([JSONMember])

    public var typeName: String {
        switch self {
        case .null: return "null"
        case .boolean: return "boolean"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    public var isContainer: Bool {
        switch self {
        case .array, .object: return true
        default: return false
        }
    }

    public var childCount: Int {
        switch self {
        case .array(let items): return items.count
        case .object(let members): return members.count
        default: return 0
        }
    }

    /// Short single-line summary used by the tree preview.
    public var summary: String {
        switch self {
        case .null: return "null"
        case .boolean(let value): return value ? "true" : "false"
        case .number(let number): return number.literal
        case .string(let value):
            return "\"\(JSONSerializer.escape(value))\""
        case .array(let items):
            return "[\(items.count)]"
        case .object(let members):
            return "{\(members.count)}"
        }
    }
}

public struct JSONParseIssue: Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case duplicateKey
        case unsafeNumber
    }

    public let id: Int
    public let kind: Kind
    public let path: String
    public let detail: String
    public let location: JSONLocation

    public init(id: Int, kind: Kind, path: String, detail: String, location: JSONLocation) {
        self.id = id
        self.kind = kind
        self.path = path
        self.detail = detail
        self.location = location
    }

    public var titleKey: String {
        switch kind {
        case .duplicateKey: return "editor.json.issue.duplicate_key"
        case .unsafeNumber: return "editor.json.issue.unsafe_number"
        }
    }
}

public struct JSONDocument: Sendable, Equatable {
    public let root: JSONNode
    public let issues: [JSONParseIssue]
    public let byteCount: Int

    public init(root: JSONNode, issues: [JSONParseIssue], byteCount: Int) {
        self.root = root
        self.issues = issues
        self.byteCount = byteCount
    }

    public var hasDuplicateKeys: Bool {
        issues.contains { $0.kind == .duplicateKey }
    }

    public var hasUnsafeNumbers: Bool {
        issues.contains { $0.kind == .unsafeNumber }
    }

    /// A tree rewrite is only safe when nothing in the source would be lost. This parser
    /// always preserves order, duplicates and literals, so serialization from the parsed
    /// tree stays lossless; the flag exists so callers can refuse a rewrite whenever a
    /// future change would make one lossy.
    public var isLosslessRewriteSafe: Bool { true }
}

// MARK: - Parser

public enum JSONParser {
    public static let maxDepth = 256
    public static let maxInputBytes = 4_000_000

    public static func parse(text: String) throws -> JSONDocument {
        try parse(bytes: Array(text.utf8))
    }

    public static func parse(data: Data) throws -> JSONDocument {
        guard data.count <= maxInputBytes else {
            throw JSONParseError.sizeLimit(limit: maxInputBytes, actual: data.count)
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw JSONParseError.notUTF8
        }
        return try parse(bytes: [UInt8](data))
    }

    public static func parse(bytes: [UInt8]) throws -> JSONDocument {
        guard bytes.count <= maxInputBytes else {
            throw JSONParseError.sizeLimit(limit: maxInputBytes, actual: bytes.count)
        }
        var scanner = Scanner(bytes: bytes)
        scanner.skipWhitespace()
        let root = try scanner.parseValue(path: "$", depth: 0)
        scanner.skipWhitespace()
        guard scanner.isAtEnd else {
            throw JSONParseError.syntax("Unexpected trailing content after the JSON value", scanner.location())
        }
        return JSONDocument(root: root, issues: scanner.issues, byteCount: bytes.count)
    }

    /// One row of the flattened preview tree.
    public struct TreeRow: Sendable, Equatable, Identifiable {
        public let id: Int
        public let depth: Int
        public let key: String?
        public let node: JSONNode
        public let path: String
        public let hasIssue: Bool

        public init(id: Int, depth: Int, key: String?, node: JSONNode, path: String, hasIssue: Bool) {
            self.id = id
            self.depth = depth
            self.key = key
            self.node = node
            self.path = path
            self.hasIssue = hasIssue
        }
    }

    public static let maxTreeRows = 5_000

    /// Flattens the parsed tree for display. Rows are capped; `isTruncated` reports the cut.
    public static func treeRows(
        for document: JSONDocument,
        limit: Int = maxTreeRows
    ) -> (rows: [TreeRow], isTruncated: Bool) {
        var rows: [TreeRow] = []
        var truncated = false
        let issuePaths = Set(document.issues.map(\.path))
        var nextID = 0

        func visit(_ node: JSONNode, key: String?, path: String, depth: Int) {
            if rows.count >= limit {
                truncated = true
                return
            }
            rows.append(
                TreeRow(
                    id: nextID,
                    depth: depth,
                    key: key,
                    node: node,
                    path: path,
                    hasIssue: issuePaths.contains(path)
                )
            )
            nextID += 1

            switch node {
            case .array(let items):
                for (index, item) in items.enumerated() {
                    visit(item, key: nil, path: "\(path)[\(index)]", depth: depth + 1)
                }
            case .object(let members):
                for member in members {
                    visit(member.value, key: member.key, path: childPath(parent: path, key: member.key), depth: depth + 1)
                }
            default:
                break
            }
        }

        visit(document.root, key: nil, path: "$", depth: 0)
        return (rows, truncated)
    }

    static func childPath(parent: String, key: String) -> String {
        let needsQuotes = key.isEmpty || key.contains { $0 == "." || $0 == "[" || $0 == "]" || $0 == " " }
        if needsQuotes {
            return "\(parent)[\"\(JSONSerializer.escape(key))\")]"
        }
        return "\(parent).\(key)"
    }

    // MARK: Scanner

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var issues: [JSONParseIssue] = []
        private var memberCounter = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        var isAtEnd: Bool { index >= bytes.count }

        mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    index += 1
                default:
                    return
                }
            }
        }

        func location(at offset: Int? = nil) -> JSONLocation {
            let target = min(offset ?? index, bytes.count)
            var line = 1
            var column = 1
            var cursor = 0
            while cursor < target {
                if bytes[cursor] == 0x0A {
                    line += 1
                    column = 1
                } else {
                    column += 1
                }
                cursor += 1
            }
            return JSONLocation(offset: target, line: line, column: column)
        }

        mutating func parseValue(path: String, depth: Int) throws -> JSONNode {
            guard depth <= JSONParser.maxDepth else {
                throw JSONParseError.depthLimit(JSONParser.maxDepth)
            }
            guard index < bytes.count else {
                throw JSONParseError.syntax("Unexpected end of JSON input", location())
            }
            switch bytes[index] {
            case 0x7B: // {
                return try parseObject(path: path, depth: depth)
            case 0x5B: // [
                return try parseArray(path: path, depth: depth)
            case 0x22: // "
                return .string(try parseString())
            case 0x74: // t
                try expect(literal: "true")
                return .boolean(true)
            case 0x66: // f
                try expect(literal: "false")
                return .boolean(false)
            case 0x6E: // n
                try expect(literal: "null")
                return .null
            default:
                return try parseNumber(path: path)
            }
        }

        private mutating func expect(literal: String) throws {
            let pattern = Array(literal.utf8)
            guard index + pattern.count <= bytes.count else {
                throw JSONParseError.syntax("Expected \(literal)", location())
            }
            for offset in 0..<pattern.count where bytes[index + offset] != pattern[offset] {
                throw JSONParseError.syntax("Expected \(literal)", location())
            }
            index += pattern.count
        }

        private mutating func parseObject(path: String, depth: Int) throws -> JSONNode {
            index += 1 // {
            var members: [JSONMember] = []
            var seenKeys = Set<String>()
            skipWhitespace()
            if index < bytes.count, bytes[index] == 0x7D {
                index += 1
                return .object(members)
            }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x22 else {
                    throw JSONParseError.syntax("Expected an object key string", location())
                }
                let keyLocation = location()
                let key = try parseString()
                if seenKeys.contains(key) {
                    issues.append(
                        JSONParseIssue(
                            id: issues.count,
                            kind: .duplicateKey,
                            path: JSONParser.childPath(parent: path, key: key),
                            detail: key,
                            location: keyLocation
                        )
                    )
                } else {
                    seenKeys.insert(key)
                }
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x3A else {
                    throw JSONParseError.syntax("Expected ':' after the object key \"\(key)\"", location())
                }
                index += 1
                skipWhitespace()
                let childPath = JSONParser.childPath(parent: path, key: key)
                let value = try parseValue(path: childPath, depth: depth + 1)
                memberCounter += 1
                members.append(JSONMember(id: memberCounter, key: key, value: value, location: keyLocation))
                skipWhitespace()
                guard index < bytes.count else {
                    throw JSONParseError.syntax("Unterminated object", location())
                }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                }
                if bytes[index] == 0x7D {
                    index += 1
                    return .object(members)
                }
                throw JSONParseError.syntax("Expected ',' or '}' in object", location())
            }
        }

        private mutating func parseArray(path: String, depth: Int) throws -> JSONNode {
            index += 1 // [
            var items: [JSONNode] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == 0x5D {
                index += 1
                return .array(items)
            }
            var elementIndex = 0
            while true {
                skipWhitespace()
                let value = try parseValue(path: "\(path)[\(elementIndex)]", depth: depth + 1)
                items.append(value)
                elementIndex += 1
                skipWhitespace()
                guard index < bytes.count else {
                    throw JSONParseError.syntax("Unterminated array", location())
                }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                }
                if bytes[index] == 0x5D {
                    index += 1
                    return .array(items)
                }
                throw JSONParseError.syntax("Expected ',' or ']' in array", location())
            }
        }

        private mutating func parseString() throws -> String {
            index += 1 // opening quote
            var out: [UInt8] = []
            while true {
                guard index < bytes.count else {
                    throw JSONParseError.syntax("Unterminated string", location())
                }
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if byte == 0x5C {
                    index += 1
                    guard index < bytes.count else {
                        throw JSONParseError.syntax("Unterminated escape sequence", location())
                    }
                    let escape = bytes[index]
                    index += 1
                    switch escape {
                    case 0x22: out.append(0x22)
                    case 0x5C: out.append(0x5C)
                    case 0x2F: out.append(0x2F)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        let first = try parseHex4()
                        if first >= 0xD800 && first <= 0xDBFF {
                            guard index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                                throw JSONParseError.syntax("Unpaired surrogate escape", location())
                            }
                            index += 2
                            let second = try parseHex4()
                            guard second >= 0xDC00 && second <= 0xDFFF else {
                                throw JSONParseError.syntax("Invalid low surrogate escape", location())
                            }
                            let combined = 0x10000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
                            guard let scalar = UnicodeScalar(combined) else {
                                throw JSONParseError.syntax("Invalid surrogate pair", location())
                            }
                            out.append(contentsOf: Array(String(scalar).utf8))
                        } else if first >= 0xDC00 && first <= 0xDFFF {
                            throw JSONParseError.syntax("Unexpected low surrogate escape", location())
                        } else {
                            guard let scalar = UnicodeScalar(UInt32(first)) else {
                                throw JSONParseError.syntax("Invalid \\u escape", location())
                            }
                            out.append(contentsOf: Array(String(scalar).utf8))
                        }
                    default:
                        throw JSONParseError.syntax("Invalid escape sequence", location())
                    }
                    continue
                }
                if byte < 0x20 {
                    throw JSONParseError.syntax("Unescaped control character in string", location())
                }
                out.append(byte)
                index += 1
            }
        }

        private mutating func parseHex4() throws -> UInt16 {
            guard index + 4 <= bytes.count else {
                throw JSONParseError.syntax("Truncated \\u escape", location())
            }
            var value: UInt16 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                let digit: UInt16
                switch byte {
                case 0x30...0x39: digit = UInt16(byte - 0x30)
                case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
                case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
                default:
                    throw JSONParseError.syntax("Invalid hexadecimal digit in \\u escape", location())
                }
                value = value << 4 | digit
                index += 1
            }
            return value
        }

        private mutating func parseNumber(path: String) throws -> JSONNode {
            let start = index
            if index < bytes.count, bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count else {
                throw JSONParseError.syntax("Incomplete number", location())
            }
            if bytes[index] == 0x30 {
                index += 1
                if index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    throw JSONParseError.syntax("Numbers cannot have leading zeros", location())
                }
            } else if bytes[index] >= 0x31, bytes[index] <= 0x39 {
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
            } else {
                throw JSONParseError.syntax("Expected a JSON value", location(at: start))
            }

            var isInteger = true
            if index < bytes.count, bytes[index] == 0x2E {
                isInteger = false
                index += 1
                let fractionStart = index
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
                guard index > fractionStart else {
                    throw JSONParseError.syntax("Missing digits after the decimal point", location())
                }
            }
            if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                isInteger = false
                index += 1
                if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
                let exponentStart = index
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
                guard index > exponentStart else {
                    throw JSONParseError.syntax("Missing digits in the exponent", location())
                }
            }

            let literal = String(decoding: bytes[start..<index], as: UTF8.self)
            let doubleValue = Double(literal) ?? .infinity
            let digits = JSONParser.significantDigitCount(literal)
            let number = JSONNumber(
                literal: literal,
                doubleValue: doubleValue,
                significantDigits: digits,
                isIntegerLiteral: isInteger
            )
            if !number.isSafeForDouble {
                issues.append(
                    JSONParseIssue(
                        id: issues.count,
                        kind: .unsafeNumber,
                        path: path,
                        detail: literal,
                        location: location(at: start)
                    )
                )
            }
            return .number(number)
        }
    }

    /// Counts significant mantissa digits, ignoring sign, decimal point and exponent.
    static func significantDigitCount(_ literal: String) -> Int {
        var count = 0
        var seenNonZero = false
        var inExponent = false
        for character in literal {
            if character == "e" || character == "E" {
                inExponent = true
                continue
            }
            if inExponent { continue }
            if character == "-" || character == "+" || character == "." { continue }
            if character == "0" && !seenNonZero { continue }
            seenNonZero = true
            count += 1
        }
        return count
    }
}

// MARK: - Lossless serializer

public enum JSONSerializer {
    /// Re-serializes a parsed tree. Member order, duplicate keys and number literals are
    /// preserved verbatim, so this is a semantic no-op and never a lossy rewrite.
    public static func serialize(_ node: JSONNode, pretty: Bool) -> String {
        var out = ""
        write(node, into: &out, pretty: pretty, indent: 0)
        return out
    }

    private static func write(_ node: JSONNode, into out: inout String, pretty: Bool, indent: Int) {
        switch node {
        case .null:
            out += "null"
        case .boolean(let value):
            out += value ? "true" : "false"
        case .number(let number):
            out += number.literal
        case .string(let value):
            out += "\"\(escape(value))\""
        case .array(let items):
            if items.isEmpty {
                out += "[]"
                return
            }
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                if pretty {
                    out += "\n" + String(repeating: " ", count: (indent + 1) * 2)
                }
                write(item, into: &out, pretty: pretty, indent: indent + 1)
            }
            if pretty {
                out += "\n" + String(repeating: " ", count: indent * 2)
            }
            out += "]"
        case .object(let members):
            if members.isEmpty {
                out += "{}"
                return
            }
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                if pretty {
                    out += "\n" + String(repeating: " ", count: (indent + 1) * 2)
                }
                out += "\"\(escape(member.key))\":"
                if pretty { out += " " }
                write(member.value, into: &out, pretty: pretty, indent: indent + 1)
            }
            if pretty {
                out += "\n" + String(repeating: " ", count: indent * 2)
            }
            out += "}"
        }
    }

    public static func escape(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count + 8)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}
