//
//  DocumentCodec.swift
//  Osmium
//
//  Plist codec & search, semantically lossless text codec, and regex syntax
//  tokenizer adapted from WQ Files (WQPlistEditorSupport.h, WQPlistSearch.h,
//  WQTextSupport.h, WQSyntax.h/.m, WQPlistEditor.m).
//

import CoreFoundation
import CryptoKit
import Foundation

// MARK: - Thread-safe ISO 8601 formatters & Syntax Regex Cache

private final class LockedDateFormatters: @unchecked Sendable {
    static let shared = LockedDateFormatters()

    private let lock = NSLock()
    private let whole: ISO8601DateFormatter
    private let fractional: ISO8601DateFormatter

    private init() {
        let wholeFormatter = ISO8601DateFormatter()
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.whole = wholeFormatter
        self.fractional = fractionalFormatter
    }

    func string(from date: Date, fractional: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        return (fractional ? self.fractional : self.whole).string(from: date)
    }

    func date(from text: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return whole.date(from: text) ?? fractional.date(from: text)
    }
}

private final class SyntaxRegexCache: @unchecked Sendable {
    struct CompiledLanguage: Sendable {
        let regex: NSRegularExpression
        let kinds: [SyntaxTokenKind]
    }

    static let shared = SyntaxRegexCache()

    private let lock = NSLock()
    private var entries: [String: CompiledLanguage?] = [:]

    func compiled(for language: String, builder: () -> CompiledLanguage?) -> CompiledLanguage? {
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[language] {
            return existing
        }
        let built = builder()
        entries[language] = built
        return built
    }
}

// MARK: - Incremental Plist Search Session (WQPlistSearch.h)

public final class PlistSearchSession {
    public static let defaultMaxMatches = 500

    private struct Frame {
        let container: PlistValue
        let keys: [String]? // nil for arrays
        let cameFrom: PlistPathSegment?
        var nextIndex: Int
    }

    private let query: String
    private let maxMatches: Int
    private var stack: [Frame] = []

    public private(set) var matches: [PlistSearchMatch] = []
    public private(set) var isFinished: Bool = false
    public private(set) var isLimited: Bool = false

    public init(container: PlistValue, query: String, maxMatches: Int = PlistSearchSession.defaultMaxMatches) {
        self.query = query
        self.maxMatches = max(1, maxMatches)
        if !query.isEmpty {
            enter(container, from: nil)
        } else {
            self.isFinished = true
        }
    }

    private func enter(_ value: PlistValue, from segment: PlistPathSegment?) {
        switch value {
        case .dictionary(let dict):
            let rawKeys = Array(dict.keys)
            let orderedKeys = rawKeys.count > 5000
                ? rawKeys
                : rawKeys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            stack.append(Frame(container: value, keys: orderedKeys, cameFrom: segment, nextIndex: 0))
        case .array:
            stack.append(Frame(container: value, keys: nil, cameFrom: segment, nextIndex: 0))
        default:
            break
        }
    }

    private func textMatches(_ text: String) -> Bool {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    private func valueMatches(_ value: PlistValue) -> Bool {
        switch value {
        case .string(let s):
            return textMatches(s)
        case .integer(let i):
            return textMatches(String(i))
        case .unsignedInteger(let u):
            return textMatches(String(u))
        case .real(let d):
            return textMatches(NSNumber(value: d).stringValue)
        case .date(let date):
            return textMatches(DocumentCodec.formatPlistDate(date))
        case .boolean, .data, .array, .dictionary, .keyedArchiveUID:
            return false
        }
    }

    /// Continues searching until `deadline` (`CFAbsoluteTime`) or completion.
    /// Returns `true` when finished.
    @discardableResult
    public func step(until deadline: CFAbsoluteTime) -> Bool {
        if isFinished { return true }
        var looked = 0
        while !stack.isEmpty && !isLimited {
            looked += 1
            if looked % 32 == 0 && CFAbsoluteTimeGetCurrent() >= deadline {
                return false
            }
            let topIndex = stack.count - 1
            let keySegment: PlistPathSegment
            let childValue: PlistValue
            let matchedByKey: Bool

            if let keys = stack[topIndex].keys {
                guard case .dictionary(let dict) = stack[topIndex].container else {
                    stack.removeLast()
                    continue
                }
                if stack[topIndex].nextIndex >= keys.count {
                    stack.removeLast()
                    continue
                }
                let key = keys[stack[topIndex].nextIndex]
                stack[topIndex].nextIndex += 1
                guard let value = dict[key] else { continue }
                keySegment = .key(key)
                childValue = value
                matchedByKey = textMatches(key)
            } else {
                guard case .array(let array) = stack[topIndex].container else {
                    stack.removeLast()
                    continue
                }
                let idx = stack[topIndex].nextIndex
                if idx >= array.count {
                    stack.removeLast()
                    continue
                }
                stack[topIndex].nextIndex += 1
                keySegment = .index(idx)
                childValue = array[idx]
                matchedByKey = false
            }

            if matchedByKey || valueMatches(childValue) {
                let path = stack.compactMap(\.cameFrom)
                matches.append(PlistSearchMatch(path: path, key: keySegment, value: childValue))
                if matches.count >= maxMatches {
                    isLimited = true
                    break
                }
            }
            enter(childValue, from: keySegment)
        }
        isFinished = true
        return true
    }

    public func currentResult() -> PlistSearchResult {
        PlistSearchResult(matches: matches, isFinished: isFinished, isLimited: isLimited)
    }
}

// MARK: - DocumentCodec

public struct DocumentCodec: DocumentCodecProtocol, Sendable {
    // Portable limits from WQPlistEditorSupport.h
    public static let maxDisplayedStringCharacters = 512
    public static let maxStringInputCharacters = 64 * 1024
    public static let maxDataBytes = 4 * 1024
    public static let maxDataInputCharacters = 16 * 1024
    public static let maxSerializedBytes = 64 * 1024 * 1024
    public static let maxEditableNodes = 2_000_000

    // Limits from WQSyntax.m
    public static let maxSyntaxLength = 1024 * 1024
    public static let syntaxTimeLimit: CFTimeInterval = 4.0

    private let ioHooks: POSIXIOHooks

    public init(ioHooks: POSIXIOHooks = .system) {
        self.ioHooks = ioHooks
    }

    // MARK: - Plist Support Helpers (WQPlistEditorSupport.h)

    public static func countFoundationNodes(_ value: Any, budget: inout Int) -> Bool {
        if budget == 0 { return false }
        budget -= 1
        if let array = value as? NSArray {
            for item in array {
                if !countFoundationNodes(item, budget: &budget) { return false }
            }
        } else if let dict = value as? NSDictionary {
            for (_, item) in dict {
                if !countFoundationNodes(item, budget: &budget) { return false }
            }
        }
        return true
    }

    public static func countPlistNodes(_ value: PlistValue, budget: inout Int) -> Bool {
        if budget == 0 { return false }
        budget -= 1
        switch value {
        case .array(let items):
            for item in items {
                if !countPlistNodes(item, budget: &budget) { return false }
            }
        case .dictionary(let dict):
            for (_, item) in dict {
                if !countPlistNodes(item, budget: &budget) { return false }
            }
        default:
            break
        }
        return true
    }

    public static func isStringInputWithinLimit(_ text: String) -> Bool {
        text.utf16.count <= maxStringInputCharacters
    }

    public static func isDataInputWithinLimit(_ text: String) -> Bool {
        text.utf16.count <= maxDataInputCharacters
    }

    public static func isSerializedDataWithinLimit(_ data: Data) -> Bool {
        data.count <= maxSerializedBytes
    }

    public static func boundedStringPreview(
        _ value: String,
        emptyPlaceholder: String = "(empty)",
        suffixBuilder: (Int) -> String = { " … (\($0) chars)" }
    ) -> String {
        let ns = value as NSString
        if ns.length == 0 { return emptyPlaceholder }
        if ns.length <= maxDisplayedStringCharacters { return value }

        let suffix = suffixBuilder(ns.length)
        let suffixLen = (suffix as NSString).length
        var prefixLength = suffixLen < maxDisplayedStringCharacters
            ? maxDisplayedStringCharacters - suffixLen
            : 0
        if prefixLength > 0 {
            let lastRange = ns.rangeOfComposedCharacterSequence(at: prefixLength - 1)
            if NSMaxRange(lastRange) > prefixLength {
                prefixLength = lastRange.location
            }
        }
        return ns.substring(to: prefixLength) + suffix
    }

    public static func formatPlistDate(_ date: Date) -> String {
        let t = date.timeIntervalSinceReferenceDate
        return LockedDateFormatters.shared.string(from: date, fractional: t != floor(t))
    }

    public static func parsePlistDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return LockedDateFormatters.shared.date(from: trimmed)
    }

    public static func hasFractionalDate(_ value: PlistValue) -> Bool {
        switch value {
        case .date(let date):
            let t = date.timeIntervalSinceReferenceDate
            return t != floor(t)
        case .array(let items):
            return items.contains { hasFractionalDate($0) }
        case .dictionary(let dict):
            return dict.values.contains { hasFractionalDate($0) }
        default:
            return false
        }
    }

    public static func hasFractionalDate(foundationValue value: Any) -> Bool {
        if let date = value as? Date {
            let t = date.timeIntervalSinceReferenceDate
            return t != floor(t)
        }
        if let dict = value as? NSDictionary {
            for (_, v) in dict {
                if hasFractionalDate(foundationValue: v) { return true }
            }
        } else if let array = value as? NSArray {
            for v in array {
                if hasFractionalDate(foundationValue: v) { return true }
            }
        }
        return false
    }

    /// Parses whole numbers from `Int64.min` through `UInt64.max` without clamping.
    /// Rejects non-ASCII digits, floats, hex prefixes, or out-of-range values.
    public static func parsePlistInteger(_ text: String) -> PlistValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf16.count <= 64 else { return nil }
        let scalars = Array(trimmed.unicodeScalars)
        var index = 0
        var negative = false
        if scalars[0] == "-" {
            negative = true
            index = 1
        } else if scalars[0] == "+" {
            index = 1
        }
        guard index < scalars.count else { return nil }
        for i in index..<scalars.count {
            let v = scalars[i].value
            guard v >= 0x30 && v <= 0x39 else { return nil }
        }
        if negative {
            guard let value = Int64(trimmed) else { return nil }
            return .integer(value)
        }
        let unsignedString = scalars[0] == "+" ? String(trimmed.dropFirst()) : trimmed
        guard let value = UInt64(unsignedString) else { return nil }
        if value <= UInt64(Int64.max) {
            return .integer(Int64(value))
        }
        return .unsignedInteger(value)
    }

    /// Parses finite real numbers, accepting `.` or a single `,` as decimal separator.
    public static func parsePlistReal(_ text: String) -> Double? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf16.count <= 64 else { return nil }
        if !trimmed.contains("."), trimmed.components(separatedBy: ",").count == 2 {
            trimmed = trimmed.replacingOccurrences(of: ",", with: ".")
        }
        let scanner = Scanner(string: trimmed)
        scanner.locale = Locale(identifier: "en_US_POSIX")
        scanner.charactersToBeSkipped = nil
        guard let value = scanner.scanDouble(), scanner.isAtEnd, value.isFinite else {
            return nil
        }
        return value
    }

    public static func looksLikeStoredPlist(_ data: Data) -> Bool {
        let count = data.count
        return data.withUnsafeBytes { raw -> Bool in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            if count >= 8, memcmp(bytes, "bplist0", 7) == 0 {
                return true
            }
            var i = 0
            if count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                i = 3
            }
            while i < count && (bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0D || bytes[i] == 0x0A) {
                i += 1
            }
            let heads = ["<?xml", "<!DOCTYPE plist", "<plist"]
            for head in heads {
                let headBytes = Array(head.utf8)
                if count - i >= headBytes.count && memcmp(bytes.advanced(by: i), headBytes, headBytes.count) == 0 {
                    return true
                }
            }
            return false
        }
    }

    // MARK: - Plist Decode / Encode / Edit / Search

    public func loadPlist(at url: URL) throws -> PlistDocumentSnapshot {
        let loaded = try POSIXFileIO.readRegularFileWithGeneration(
            at: url,
            maxBytes: Self.maxSerializedBytes,
            hooks: ioHooks
        )
        return try decodePlist(from: loaded.data, sourceGeneration: loaded.generation)
    }

    public func decodePlist(from data: Data, sourceGeneration: FileGenerationStamp? = nil) throws -> PlistDocumentSnapshot {
        guard Self.isSerializedDataWithinLimit(data) else {
            throw EditorError.sizeLimitExceeded(limitBytes: Self.maxSerializedBytes, actualBytes: data.count)
        }
        var rawFormat: PropertyListSerialization.PropertyListFormat = .binary
        let parsed: Any
        do {
            parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: &rawFormat)
        } catch {
            throw EditorError.serializationFailed("Not a valid property list: \(error.localizedDescription)")
        }

        var budget = Self.maxEditableNodes
        guard Self.countFoundationNodes(parsed, budget: &budget) else {
            throw EditorError.nodeBudgetExceeded(limit: Self.maxEditableNodes)
        }

        let format = PlistFormat(foundationFormat: rawFormat)
        let root = try Self.fromFoundation(parsed)
        let isReadOnly = !format.isWritable || !root.isContainer
        return PlistDocumentSnapshot(
            root: root,
            format: format,
            isReadOnly: isReadOnly,
            sourceGeneration: sourceGeneration,
            sourceSHA256: Self.sha256Hex(data)
        )
    }

    public func encodePlist(_ value: PlistValue, format: PlistFormat) throws -> Data {
        guard format.isWritable, let foundationFormat = format.foundationFormat else {
            throw EditorError.unsupportedFormat(
                "Property list format \(format.displayName) is read-only and cannot be serialized directly."
            )
        }
        if format == .xml && Self.hasFractionalDate(value) {
            throw EditorError.fractionalDateUnsupportedInXML
        }
        var budget = Self.maxEditableNodes
        guard Self.countPlistNodes(value, budget: &budget) else {
            throw EditorError.nodeBudgetExceeded(limit: Self.maxEditableNodes)
        }
        let foundationObj = try Self.toFoundation(value)
        let encoded: Data
        do {
            encoded = try PropertyListSerialization.data(fromPropertyList: foundationObj, format: foundationFormat, options: 0)
        } catch {
            throw EditorError.serializationFailed("Property list serialization failed: \(error.localizedDescription)")
        }
        guard Self.isSerializedDataWithinLimit(encoded) else {
            throw EditorError.sizeLimitExceeded(limitBytes: Self.maxSerializedBytes, actualBytes: encoded.count)
        }
        // Validate round-trip parse before returning bytes for persistence.
        do {
            _ = try PropertyListSerialization.propertyList(from: encoded, options: [], format: nil)
        } catch {
            throw EditorError.verificationFailed("Serialized property list failed re-parse validation: \(error.localizedDescription)")
        }
        return encoded
    }

    public func savePlist(
        _ value: PlistValue,
        format: PlistFormat,
        to targetURL: URL,
        expectedGeneration: FileGenerationStamp?,
        context: EditorWriteContext,
        writer: any EditorDocumentWriter
    ) async throws -> (generation: FileGenerationStamp, receipt: EditorCommitReceipt) {
        let encoded = try encodePlist(value, format: format)
        return try await writer.saveDocumentData(
            encoded,
            to: targetURL,
            expectedGeneration: expectedGeneration,
            context: context
        )
    }

    public func applyPlistEdits(_ operations: [PlistEditOperation], to root: PlistValue) throws -> PlistValue {
        var current = root
        for operation in operations {
            current = try applySingleEdit(operation, to: current)
        }
        return current
    }

    public func xmlView(for data: Data, xmlLimit: Int = 4 * 1024 * 1024) -> PlistXMLViewResult {
        guard Self.looksLikeStoredPlist(data) else { return .none }
        var rawFormat: PropertyListSerialization.PropertyListFormat = .binary
        guard let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: &rawFormat) else {
            return .none
        }
        let format = PlistFormat(foundationFormat: rawFormat)
        guard format == .binary || format == .xml else { return .none }
        var budget = Self.maxEditableNodes
        guard Self.countFoundationNodes(parsed, budget: &budget) else { return .none }
        guard let xmlData = try? PropertyListSerialization.data(fromPropertyList: parsed, format: .xml, options: 0),
              xmlData.count <= xmlLimit,
              let xmlText = String(data: xmlData, encoding: .utf8)
        else {
            return .none
        }
        if format == .binary && Self.hasFractionalDate(foundationValue: parsed) {
            return .readOnlyFractionalDates(xml: xmlText, format: format)
        }
        return .editable(xml: xmlText, format: format)
    }

    public func searchPlist(
        _ container: PlistValue,
        query: String,
        maxMatches: Int = PlistSearchSession.defaultMaxMatches
    ) -> PlistSearchResult {
        let session = PlistSearchSession(container: container, query: query, maxMatches: maxMatches)
        _ = session.step(until: CFAbsoluteTimeGetCurrent() + 60)
        return session.currentResult()
    }

    // MARK: - Text Support & Semantically Lossless Save (WQTextSupport.h)

    /// Returns the length of `data` without a UTF-8 multi-byte character cut off at its end.
    /// Invalid bytes earlier in `data` are intentionally preserved so decoding still rejects them.
    public static func utf8CompletePrefixLength(_ data: Data) -> Int {
        let length = data.count
        guard length > 0 else { return 0 }
        return data.withUnsafeBytes { raw -> Int in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            var trailing = 0
            while trailing < 3 && trailing < length && (bytes[length - 1 - trailing] & 0xC0) == 0x80 {
                trailing += 1
            }
            if trailing == length {
                return length
            }
            let lead = bytes[length - 1 - trailing]
            let needed: Int
            if (lead & 0x80) == 0x00 {
                needed = 1
            } else if (lead & 0xE0) == 0xC0 {
                needed = 2
            } else if (lead & 0xF0) == 0xE0 {
                needed = 3
            } else if (lead & 0xF8) == 0xF0 {
                needed = 4
            } else {
                needed = 0
            }
            if needed == 0 || trailing + 1 >= needed {
                return length
            }
            return length - 1 - trailing
        }
    }

    public static func utf8Prefix(_ data: Data, limit: Int) -> Data {
        if data.count <= limit { return data }
        guard limit > 0 else { return Data() }
        let cut = data.prefix(limit)
        let validLen = utf8CompletePrefixLength(Data(cut))
        return Data(cut.prefix(validLen))
    }

    public func loadText(
        at url: URL,
        previewByteLimit: Int? = nil,
        allowLossyLatin1Fallback: Bool = false
    ) throws -> (document: DecodedTextDocument, generation: FileGenerationStamp) {
        let readLimit = previewByteLimit.map { $0 + 1 }
        let fd = try POSIXFileIO.openRegularForReading(at: url)
        defer { Darwin.close(fd) }
        let before = try POSIXFileIO.captureGeneration(fd: fd, pathForError: url.path)
        let targetLength: Int
        if let readLimit {
            targetLength = Int(min(before.size, UInt64(readLimit)))
        } else {
            guard before.size <= UInt64(Self.maxSerializedBytes) else {
                throw EditorError.sizeLimitExceeded(limitBytes: Self.maxSerializedBytes, actualBytes: Int(min(before.size, UInt64(Int.max))))
            }
            targetLength = Int(before.size)
        }
        let raw = try POSIXFileIO.preadRange(fd: fd, offset: 0, length: targetLength, requireExactLength: true, hooks: ioHooks)
        let after = try POSIXFileIO.captureGeneration(fd: fd, pathForError: url.path)
        guard after == before else {
            throw EditorError.generationChanged("The file changed while it was being read. Open it again.")
        }
        let doc = try decodeText(
            from: raw,
            fileName: url.lastPathComponent,
            previewByteLimit: previewByteLimit,
            allowLossyLatin1Fallback: allowLossyLatin1Fallback
        )
        return (doc, after)
    }

    public func decodeText(
        from data: Data,
        fileName: String,
        previewByteLimit: Int? = nil,
        allowLossyLatin1Fallback: Bool = false
    ) throws -> DecodedTextDocument {
        let truncated: Bool
        let workingData: Data
        if let limit = previewByteLimit, data.count > limit {
            truncated = true
            workingData = Data(data.prefix(limit))
        } else {
            truncated = false
            workingData = data
        }

        let (encoding, hasBOM, payload) = detectEncodingAndStripBOM(workingData)
        let decodedRaw: String
        let finalEncoding: TextEncodingKind

        switch encoding {
        case .utf8:
            let slice = truncated ? Self.utf8Prefix(payload, limit: payload.count) : payload
            if let str = String(data: slice, encoding: .utf8), !str.contains("\0") {
                decodedRaw = str
                finalEncoding = .utf8
            } else if allowLossyLatin1Fallback, !hasBOM,
                      let latin1 = String(data: payload, encoding: .isoLatin1), !latin1.contains("\0") {
                decodedRaw = latin1
                finalEncoding = .isoLatin1
            } else {
                throw EditorError.encodingFailed("File bytes are not valid UTF-8 text (or contain NUL bytes).")
            }
        case .utf16LittleEndian:
            let alignedLen = truncated ? (payload.count & ~1) : payload.count
            let slice = payload.prefix(alignedLen)
            guard let str = String(data: slice, encoding: .utf16LittleEndian), !str.contains("\0") else {
                throw EditorError.encodingFailed("File bytes are not valid UTF-16LE text.")
            }
            decodedRaw = str
            finalEncoding = .utf16LittleEndian
        case .utf16BigEndian:
            let alignedLen = truncated ? (payload.count & ~1) : payload.count
            let slice = payload.prefix(alignedLen)
            guard let str = String(data: slice, encoding: .utf16BigEndian), !str.contains("\0") else {
                throw EditorError.encodingFailed("File bytes are not valid UTF-16BE text.")
            }
            decodedRaw = str
            finalEncoding = .utf16BigEndian
        case .isoLatin1:
            guard let str = String(data: payload, encoding: .isoLatin1), !str.contains("\0") else {
                throw EditorError.encodingFailed("File bytes could not be decoded as ISO Latin-1 text.")
            }
            decodedRaw = str
            finalEncoding = .isoLatin1
        }

        let lineEnding = Self.detectLineEnding(decodedRaw)
        let hasTrailingNewline = decodedRaw.hasSuffix("\n") || decodedRaw.hasSuffix("\r")

        // Normalize uniform CRLF/CR to LF for UI editing while keeping `.mixed` untouched.
        let editableText: String
        switch lineEnding {
        case .crlf:
            editableText = decodedRaw.replacingOccurrences(of: "\r\n", with: "\n")
        case .cr:
            editableText = decodedRaw.replacingOccurrences(of: "\r", with: "\n")
        case .lf, .mixed, .none:
            editableText = decodedRaw
        }

        let metadata = TextDocumentMetadata(
            encoding: finalEncoding,
            hasBOM: hasBOM,
            lineEnding: lineEnding,
            hasTrailingNewline: hasTrailingNewline,
            isTruncated: truncated,
            originalByteCount: data.count,
            originalSHA256: Self.sha256Hex(data)
        )
        let syntaxLanguage = truncated ? nil : detectSyntaxLanguage(fileName: fileName, text: editableText)
        return DecodedTextDocument(text: editableText, metadata: metadata, syntaxLanguage: syntaxLanguage)
    }

    public func encodeText(_ text: String, preserving metadata: TextDocumentMetadata) throws -> Data {
        guard !metadata.isTruncated else {
            throw EditorError.readOnlyDocument("Truncated text previews cannot be saved without loading the full file.")
        }

        let formattedText: String
        switch metadata.lineEnding {
        case .crlf:
            // Normalize any stray CRLF first so we never double-convert to CRCRLF.
            let lfOnly = text.replacingOccurrences(of: "\r\n", with: "\n")
            formattedText = lfOnly.replacingOccurrences(of: "\n", with: "\r\n")
        case .cr:
            let lfOnly = text.replacingOccurrences(of: "\r\n", with: "\n")
            formattedText = lfOnly.replacingOccurrences(of: "\n", with: "\r")
        case .lf, .mixed, .none:
            formattedText = text
        }

        var output = Data()
        switch metadata.encoding {
        case .utf8:
            if metadata.hasBOM {
                output.append(contentsOf: [0xEF, 0xBB, 0xBF])
            }
            guard let encoded = formattedText.data(using: .utf8) else {
                throw EditorError.encodingFailed("Failed to encode text as UTF-8.")
            }
            output.append(encoded)
        case .utf16LittleEndian:
            if metadata.hasBOM {
                output.append(contentsOf: [0xFF, 0xFE])
            }
            guard let encoded = formattedText.data(using: .utf16LittleEndian) else {
                throw EditorError.encodingFailed("Failed to encode text as UTF-16LE.")
            }
            output.append(encoded)
        case .utf16BigEndian:
            if metadata.hasBOM {
                output.append(contentsOf: [0xFE, 0xFF])
            }
            guard let encoded = formattedText.data(using: .utf16BigEndian) else {
                throw EditorError.encodingFailed("Failed to encode text as UTF-16BE.")
            }
            output.append(encoded)
        case .isoLatin1:
            guard let encoded = formattedText.data(using: .isoLatin1) else {
                throw EditorError.encodingFailed("Text contains characters that cannot be represented in ISO Latin-1.")
            }
            output.append(encoded)
        }
        return output
    }

    public func saveText(
        _ text: String,
        preserving metadata: TextDocumentMetadata,
        to targetURL: URL,
        expectedGeneration: FileGenerationStamp?,
        context: EditorWriteContext,
        writer: any EditorDocumentWriter
    ) async throws -> (generation: FileGenerationStamp, receipt: EditorCommitReceipt) {
        let encoded = try encodeText(text, preserving: metadata)
        return try await writer.saveDocumentData(
            encoded,
            to: targetURL,
            expectedGeneration: expectedGeneration,
            context: context
        )
    }

    // MARK: - Syntax Highlighting (WQSyntax.m)

    public func detectSyntaxLanguage(fileName: String, text: String?) -> String? {
        let nsName = fileName as NSString
        var ext = nsName.pathExtension.lowercased()
        if ext.isEmpty && fileName.hasPrefix(".") && fileName.count > 1 {
            ext = String(fileName.dropFirst()).lowercased()
        }
        if !ext.isEmpty, let mapped = Self.syntaxExtensionMap[ext] {
            return mapped
        }
        guard let text, !text.isEmpty else { return nil }
        let head = String(text.prefix(200))
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#!") {
            let line = trimmed.components(separatedBy: "\n").first ?? trimmed
            if line.contains("python") { return "python" }
            if line.contains("ruby") { return "ruby" }
            if line.contains("node") { return "js" }
            if line.contains("lua") { return "lua" }
            return "shell"
        }
        if trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<!DOCTYPE") || trimmed.hasPrefix("<plist") {
            return "xml"
        }
        if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) && ext.isEmpty,
           let raw = text.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) != nil {
            return "json"
        }
        return nil
    }

    public func tokenizeSyntax(
        text: String,
        language: String,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [SyntaxToken]? {
        let nsText = text as NSString
        guard nsText.length <= Self.maxSyntaxLength else { return nil }
        guard let compiled = SyntaxRegexCache.shared.compiled(for: language, builder: {
            Self.buildSyntaxRegex(for: language)
        }) else {
            return nil
        }

        var tokens: [SyntaxToken] = []
        var stopped = false
        var checked = 0
        let started = CFAbsoluteTimeGetCurrent()
        let fullRange = NSRange(location: 0, length: nsText.length)

        compiled.regex.enumerateMatches(in: text, options: [.reportProgress], range: fullRange) { match, flags, stop in
            let isProgress = flags.contains(.progress)
            checked += 1
            if isProgress || checked % 512 == 0 {
                if (isCancelled?() == true) || (CFAbsoluteTimeGetCurrent() - started > Self.syntaxTimeLimit) {
                    stopped = true
                    stop.pointee = true
                    return
                }
            }
            guard let match, match.range.length > 0 else { return }
            let limit = min(match.numberOfRanges - 1, compiled.kinds.count)
            if limit >= 1 {
                for g in 1...limit {
                    let range = match.range(at: g)
                    if range.location == NSNotFound { continue }
                    tokens.append(
                        SyntaxToken(
                            utf16Location: range.location,
                            utf16Length: range.length,
                            kind: compiled.kinds[g - 1]
                        )
                    )
                    break
                }
            }
        }
        return stopped ? nil : tokens
    }

    // MARK: - Private Plist Conversion & Editing Helpers

    private static func fromFoundation(_ object: Any) throws -> PlistValue {
        if let dict = object as? NSDictionary {
            var out: [String: PlistValue] = [:]
            out.reserveCapacity(dict.count)
            for (rawKey, rawValue) in dict {
                guard let key = rawKey as? String else {
                    throw EditorError.serializationFailed("A property list dictionary key is not a string.")
                }
                out[key] = try fromFoundation(rawValue)
            }
            return .dictionary(out)
        }
        if let array = object as? NSArray {
            var out: [PlistValue] = []
            out.reserveCapacity(array.count)
            for item in array {
                out.append(try fromFoundation(item))
            }
            return .array(out)
        }
        if let str = object as? String {
            return .string(str)
        }
        if let num = object as? NSNumber {
            if CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID() {
                return .boolean(num.boolValue)
            }
            if CFNumberIsFloatType(num as CFNumber) {
                return .real(num.doubleValue)
            }
            if num.compare(NSNumber(value: Int64.max)) == .orderedDescending {
                return .unsignedInteger(num.uint64Value)
            }
            return .integer(num.int64Value)
        }
        if let date = object as? Date {
            return .date(date)
        }
        if let data = object as? Data {
            return .data(data)
        }
        let anyObj = object as AnyObject
        if let uid = PlistKeyedArchiveUID(rawObject: anyObj) {
            return .keyedArchiveUID(uid)
        }
        throw EditorError.serializationFailed("The property list contains an unsupported value type.")
    }

    private static func toFoundation(_ value: PlistValue) throws -> Any {
        switch value {
        case .string(let s):
            return s as NSString
        case .integer(let i):
            return NSNumber(value: i)
        case .unsignedInteger(let u):
            return NSNumber(value: u)
        case .real(let d):
            guard d.isFinite else {
                throw EditorError.serializationFailed("Property lists cannot encode non-finite real numbers.")
            }
            return NSNumber(value: d)
        case .boolean(let b):
            return NSNumber(value: b)
        case .date(let date):
            return date as NSDate
        case .data(let data):
            return data as NSData
        case .keyedArchiveUID(let uid):
            return uid.rawObject
        case .array(let items):
            let out = NSMutableArray(capacity: items.count)
            for item in items {
                out.add(try toFoundation(item))
            }
            return out.copy()
        case .dictionary(let dict):
            let out = NSMutableDictionary(capacity: dict.count)
            for (key, child) in dict {
                out[key as NSString] = try toFoundation(child)
            }
            return out.copy()
        }
    }

    private func applySingleEdit(_ operation: PlistEditOperation, to root: PlistValue) throws -> PlistValue {
        switch operation {
        case .setValue(let path, let newValue):
            return try setValue(newValue, at: path[...], in: root)
        case .remove(let path):
            guard !path.isEmpty else {
                throw EditorError.invalidInput("Cannot remove the root property list container.")
            }
            return try removeValue(at: path[...], in: root)
        case .renameKey(let parentPath, let oldKey, let newKey):
            guard !newKey.isEmpty else {
                throw EditorError.invalidInput("Dictionary key cannot be empty.")
            }
            return try mutateContainer(at: parentPath[...], in: root) { container in
                guard case .dictionary(var dict) = container else {
                    throw EditorError.invalidInput("Rename target is not a dictionary.")
                }
                guard let existing = dict[oldKey] else {
                    throw EditorError.invalidInput("Key \"\(oldKey)\" does not exist.")
                }
                if oldKey == newKey {
                    return .dictionary(dict)
                }
                guard dict[newKey] == nil else {
                    throw EditorError.invalidInput("A key named \"\(newKey)\" already exists.")
                }
                dict.removeValue(forKey: oldKey)
                dict[newKey] = existing
                return .dictionary(dict)
            }
        case .appendArrayItem(let parentPath, let value):
            return try mutateContainer(at: parentPath[...], in: root) { container in
                guard case .array(var array) = container else {
                    throw EditorError.invalidInput("Append target is not an array.")
                }
                array.append(value)
                return .array(array)
            }
        case .moveArrayItem(let parentPath, let from, let to):
            return try mutateContainer(at: parentPath[...], in: root) { container in
                guard case .array(var array) = container else {
                    throw EditorError.invalidInput("Move target is not an array.")
                }
                guard from >= 0, from < array.count, to >= 0, to < array.count else {
                    throw EditorError.invalidInput("Array move index out of range.")
                }
                let item = array.remove(at: from)
                array.insert(item, at: to)
                return .array(array)
            }
        case .patchDictionary(let path, let updates):
            return try mutateContainer(at: path[...], in: root) { container in
                guard case .dictionary(var dict) = container else {
                    throw EditorError.invalidInput("Patch target is not a dictionary.")
                }
                for (key, action) in updates {
                    switch action {
                    case .keepUnchanged:
                        // Missing-key preservation: never synthesize absent keys and never touch existing keys.
                        continue
                    case .set(let value):
                        dict[key] = value
                    case .remove:
                        dict.removeValue(forKey: key)
                    }
                }
                return .dictionary(dict)
            }
        }
    }

    private func setValue(_ value: PlistValue, at path: ArraySlice<PlistPathSegment>, in node: PlistValue) throws -> PlistValue {
        guard let head = path.first else {
            return value
        }
        let tail = path.dropFirst()
        switch (node, head) {
        case (.dictionary(var dict), .key(let key)):
            if tail.isEmpty {
                dict[key] = value
            } else {
                guard let child = dict[key] else {
                    throw EditorError.invalidInput("Missing intermediate key \"\(key)\".")
                }
                dict[key] = try setValue(value, at: tail, in: child)
            }
            return .dictionary(dict)
        case (.array(var array), .index(let index)):
            guard index >= 0 && index < array.count else {
                throw EditorError.invalidInput("Array index \(index) out of bounds.")
            }
            array[index] = tail.isEmpty ? value : try setValue(value, at: tail, in: array[index])
            return .array(array)
        default:
            throw EditorError.invalidInput("Path segment \(head.displayString) does not match container type.")
        }
    }

    private func removeValue(at path: ArraySlice<PlistPathSegment>, in node: PlistValue) throws -> PlistValue {
        guard let head = path.first else {
            throw EditorError.invalidInput("Empty removal path.")
        }
        let tail = path.dropFirst()
        switch (node, head) {
        case (.dictionary(var dict), .key(let key)):
            if tail.isEmpty {
                dict.removeValue(forKey: key)
            } else if let child = dict[key] {
                dict[key] = try removeValue(at: tail, in: child)
            }
            return .dictionary(dict)
        case (.array(var array), .index(let index)):
            guard index >= 0 && index < array.count else {
                throw EditorError.invalidInput("Array index \(index) out of bounds.")
            }
            if tail.isEmpty {
                array.remove(at: index)
            } else {
                array[index] = try removeValue(at: tail, in: array[index])
            }
            return .array(array)
        default:
            throw EditorError.invalidInput("Path segment \(head.displayString) does not match container type.")
        }
    }

    private func mutateContainer(
        at path: ArraySlice<PlistPathSegment>,
        in node: PlistValue,
        mutation: (PlistValue) throws -> PlistValue
    ) throws -> PlistValue {
        guard let head = path.first else {
            return try mutation(node)
        }
        let tail = path.dropFirst()
        switch (node, head) {
        case (.dictionary(var dict), .key(let key)):
            guard let child = dict[key] else {
                throw EditorError.invalidInput("Missing intermediate key \"\(key)\".")
            }
            dict[key] = try mutateContainer(at: tail, in: child, mutation: mutation)
            return .dictionary(dict)
        case (.array(var array), .index(let index)):
            guard index >= 0 && index < array.count else {
                throw EditorError.invalidInput("Array index \(index) out of bounds.")
            }
            array[index] = try mutateContainer(at: tail, in: array[index], mutation: mutation)
            return .array(array)
        default:
            throw EditorError.invalidInput("Path segment \(head.displayString) does not match container type.")
        }
    }

    // MARK: - Private Text Encoding / Line-Ending Helpers

    private func detectEncodingAndStripBOM(_ data: Data) -> (TextEncodingKind, Bool, Data) {
        if data.count >= 3 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            let b2 = data[data.startIndex + 2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                return (.utf8, true, Data(data.dropFirst(3)))
            }
        }
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            if b0 == 0xFF && b1 == 0xFE {
                return (.utf16LittleEndian, true, Data(data.dropFirst(2)))
            }
            if b0 == 0xFE && b1 == 0xFF {
                return (.utf16BigEndian, true, Data(data.dropFirst(2)))
            }
        }
        return (.utf8, false, data)
    }

    private static func detectLineEnding(_ text: String) -> TextLineEnding {
        var hasCRLF = false
        var hasLF = false
        var hasCR = false
        let utf16 = Array(text.utf16)
        var i = 0
        while i < utf16.count {
            let unit = utf16[i]
            if unit == 0x0D { // \r
                if i + 1 < utf16.count && utf16[i + 1] == 0x0A {
                    hasCRLF = true
                    i += 2
                    continue
                } else {
                    hasCR = true
                }
            } else if unit == 0x0A { // \n
                hasLF = true
            }
            i += 1
        }
        let kinds = (hasCRLF ? 1 : 0) + (hasLF ? 1 : 0) + (hasCR ? 1 : 0)
        if kinds == 0 { return .none }
        if kinds > 1 { return .mixed }
        if hasCRLF { return .crlf }
        if hasCR { return .cr }
        return .lf
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private Syntax Grammar (WQSyntax.m)

    private static let syntaxExtensionMap: [String: String] = {
        var map: [String: String] = [:]
        func add(_ language: String, _ extensions: String) {
            for ext in extensions.split(separator: " ") {
                map[String(ext)] = language
            }
        }
        add("xml", "xml plist html htm xhtml svg xib storyboard entitlements mobileconfig xsd xsl rss atom")
        add("json", "json jsonc json5 geojson webmanifest har ipynb")
        add("css", "css scss less")
        add("sql", "sql")
        add("ini", "ini cfg conf toml properties env gitconfig editorconfig")
        add("yaml", "yaml yml")
        add("markdown", "md markdown")
        add("python", "py pyw pyi")
        add("shell", "sh bash zsh ksh command profile bashrc zshrc")
        add("ruby", "rb gemspec podspec")
        add("lua", "lua")
        add("c", "c h m mm cc cpp cxx hpp hh hxx metal strings")
        add("js", "js mjs cjs jsx ts tsx")
        add("swift", "swift")
        add("java", "java kt kts gradle groovy scala dart cs")
        add("go", "go")
        add("rust", "rs")
        return map
    }()

    private static let dqPattern = #""(?>[^"\\\n]*)(?>(?:\\.(?>[^"\\\n]*))*)""#
    private static let sqPattern = #"'(?>[^'\\\n]*)(?>(?:\\.(?>[^'\\\n]*))*)'"#
    private static let bqPattern = #"`(?>[^`\\]*)(?>(?:\\.(?>[^`\\]*))*)`"#
    private static let numberPattern = #"\b(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)[uUlLfF]*\b"#
    private static let slashComments = #"//[^\n]*|/\*[\s\S]*?(?:\*/|$(?![\s\S]))"#
    private static let hashComment = #"#[^\n]*"#

    private static let cKeywords = """
        auto break case char const continue default do double else enum extern float for goto if inline int long
        register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while
        bool true false NULL nullptr class namespace template typename public private protected virtual override
        new delete this try catch throw using operator const_cast static_cast dynamic_cast reinterpret_cast
        id self super nil Nil YES NO BOOL SEL IMP instancetype nonatomic atomic strong weak copy assign readonly readwrite
        nullable nonnull _Nullable _Nonnull __weak __strong __block
        """
    private static let objCDirectives = #"@(?:interface|implementation|end|protocol|property|synthesize|dynamic|class|selector|encode|optional|required|import|autoreleasepool|synchronized|try|catch|finally|throw|available)\b"#
    private static let jsKeywords = """
        async await break case catch class const continue debugger default delete do else export extends false finally
        for function if import in instanceof let new null of return static super switch this throw true try typeof
        undefined var void while with yield interface type enum implements readonly private public protected
        abstract declare namespace as any number string boolean never unknown
        """
    private static let swiftKeywords = """
        associatedtype class deinit enum extension fileprivate func import init inout internal let open operator private
        protocol public rethrows static struct subscript typealias var break case continue default defer do else
        fallthrough for guard if in repeat return switch where while as catch false is nil super self Self throw
        throws true try async await some any final lazy override mutating weak unowned convenience required
        """
    private static let javaKeywords = """
        abstract assert boolean break byte case catch char class const continue default do double else enum extends
        final finally float for goto if implements import instanceof int interface long native new package private
        protected public return short static strictfp super switch synchronized this throw throws transient try void
        volatile while true false null var val fun object when is in override data sealed companion suspend
        """
    private static let goKeywords = """
        break case chan const continue default defer else fallthrough for func go goto if import interface map
        package range return select struct switch type var true false nil iota
        """
    private static let rustKeywords = """
        as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move
        mut pub ref return self Self static struct super trait true type unsafe use where while
        """
    private static let pythonKeywords = """
        and as assert async await break class continue def del elif else except False finally for from global if
        import in is lambda None nonlocal not or pass raise return True try while with yield self
        """
    private static let shellKeywords = """
        if then else elif fi case esac for select while until do done in function return exit export local readonly
        declare unset shift source alias echo printf cd test set eval exec trap break continue true false
        """
    private static let rubyKeywords = """
        alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or
        redo rescue retry return self super then true undef unless until when while yield require attr_accessor
        """
    private static let sqlKeywords = """
        select from where and or not insert into values update set delete create table index view trigger drop alter
        add column primary key foreign references unique null default join left right inner outer full cross on as
        order by group having limit offset distinct union all exists in is like glob between case when then else end
        begin commit rollback transaction pragma integer text real blob numeric asc desc if replace without rowid
        autoincrement check constraint collate cast
        """
    private static let luaKeywords = """
        and break do else elseif end false for function goto if in local nil not or repeat return then true until while
        """

    private static func wordsPattern(_ words: String) -> String {
        let items = words
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return "\\b(?:\(items.joined(separator: "|")))\\b"
    }

    private static func buildSyntaxRegex(for language: String) -> SyntaxRegexCache.CompiledLanguage? {
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        let rules: [(SyntaxTokenKind, String)]

        switch language {
        case "xml":
            rules = [
                (.comment, #"<!--[\s\S]*?(?:-->|$(?![\s\S]))"#),
                (.string, #"<!\[CDATA\[[\s\S]*?\]\]>"#),
                (.preprocessor, #"<[?!][^>]*>"#),
                (.tag, #"</?[A-Za-z_][\w:.-]*|/?>"#),
                (.attribute, #"\b[A-Za-z_][\w:.-]*(?=\s*=\s*["'])"#),
                (.string, #""[^"<]*"|'[^'<]*'"#),
                (.keyword, #"&#?\w+;"#)
            ]
        case "json":
            rules = [
                (.comment, slashComments),
                (.key, dqPattern + #"(?=\s*:)"#),
                (.string, dqPattern),
                (.keyword, #"\b(?:true|false|null)\b"#),
                (.number, #"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#)
            ]
        case "css":
            rules = [
                (.comment, #"/\*[\s\S]*?(?:\*/|$(?![\s\S]))"#),
                (.string, "\(dqPattern)|\(sqPattern)"),
                (.preprocessor, #"@[\w-]+"#),
                (.key, #"(?<![\w-])-{0,2}[A-Za-z][\w-]*+(?=\s*:(?![:\w]{0,200}\s*\{))"#),
                (.number, #"#[0-9a-fA-F]{3,8}\b|-?\b\d+(?:\.\d+)?(?:px|em|rem|%|vh|vw|s|ms|pt|deg)?"#),
                (.keyword, #"!important\b"#),
                (.tag, #"(?:[.#]|(?<![\w-]))[A-Za-z_][\w-]*+(?=[^{};]{0,400}\{)"#)
            ]
        case "sql":
            options.insert(.caseInsensitive)
            rules = [
                (.comment, #"--[^\n]*|/\*[\s\S]*?(?:\*/|$(?![\s\S]))"#),
                (.string, #"'(?>[^']*)(?>(?:''(?>[^']*))*)'"#),
                (.key, #""(?>[^"]*)(?>(?:""(?>[^"]*))*)"|`[^`]*`|\[[^\]\n]*\]"#),
                (.keyword, wordsPattern(sqlKeywords)),
                (.number, numberPattern)
            ]
        case "ini":
            rules = [
                (.comment, #"^[ \t]*[#;][^\n]*"#),
                (.tag, #"^[ \t]*\[[^\]\n]*\]"#),
                (.key, #"^[ \t]*[\w.$-]+(?=\s*[=:])"#),
                (.string, "\(dqPattern)|\(sqPattern)"),
                (.keyword, #"\b(?:true|false|yes|no|on|off|null)\b"#),
                (.number, numberPattern)
            ]
        case "yaml":
            rules = [
                (.comment, #"(?:^|(?<=\s))#[^\n]*"#),
                (.preprocessor, #"^(?:---|\.\.\.)\s*$"#),
                (.key, #"^[ \t]*(?:-\s+)?[^\s#:\-"'][^:#\n]*(?=:(?:\s|$))"#),
                (.string, "\(dqPattern)|\(sqPattern)"),
                (.keyword, #"\b(?:true|false|yes|no|on|off|null)\b|~"#),
                (.number, numberPattern)
            ]
        case "markdown":
            rules = [
                (.string, #"^```[\s\S]*?(?:^```|$(?![\s\S]))|`[^`\n]+`"#),
                (.keyword, #"^#{1,6}[^\n]*"#),
                (.tag, #"\[[^\]\n]*\]\([^)\n]*\)"#),
                (.attribute, #"\*\*[^*\n]+\*\*|__[^_\n]+__"#),
                (.comment, #"^>[^\n]*"#),
                (.number, #"^[ \t]*(?:[-*+]|\d+\.)(?=\s)"#)
            ]
        case "python", "shell", "ruby":
            let keywords = language == "python" ? pythonKeywords : (language == "shell" ? shellKeywords : rubyKeywords)
            let strings = language == "python"
                ? #"(?:[rRbBfFuU]{0,2})(?:"""[\s\S]*?(?:"""|$(?![\s\S]))|'''[\s\S]*?(?:'''|$(?![\s\S]))|\#(dqPattern)|\#(sqPattern))"#
                : "\(dqPattern)|\(sqPattern)|\(bqPattern)"
            let comment = language == "shell" ? #"(?:^|(?<=[\s;]))#[^\n]*"# : hashComment
            let preproc = language == "python" ? #"^[ \t]*@[\w.]+"# : #"\$\{[^}\n]*\}|\$[\w@#?$!*-]"#
            rules = [
                (.preprocessor, #"\A#![^\n]*"#),
                (.comment, comment),
                (.string, strings),
                (.preprocessor, preproc),
                (.keyword, wordsPattern(keywords)),
                (.number, numberPattern)
            ]
        case "lua":
            rules = [
                (.comment, #"--\[\[[\s\S]*?(?:\]\]|$(?![\s\S]))|--[^\n]*"#),
                (.string, #"\[\[[\s\S]*?\]\]|\#(dqPattern)|\#(sqPattern)"#),
                (.keyword, wordsPattern(luaKeywords)),
                (.number, numberPattern)
            ]
        case "c", "js", "swift", "java", "go", "rust":
            let keywordsMap: [String: String] = [
                "c": cKeywords,
                "js": jsKeywords,
                "swift": swiftKeywords,
                "java": javaKeywords,
                "go": goKeywords,
                "rust": rustKeywords
            ]
            guard let kw = keywordsMap[language] else { return nil }
            let isC = language == "c"
            let strings: String
            if isC {
                strings = "@?\(dqPattern)|\(sqPattern)"
            } else if language == "swift" {
                strings = #""""[\s\S]*?(?:"""|$(?![\s\S]))|\#(dqPattern)"#
            } else {
                strings = "\(dqPattern)|\(sqPattern)|\(bqPattern)"
            }
            let preproc = isC
                ? #"^[ \t]*#\s*\w+|"# + objCDirectives
                : #"^[ \t]*#!\[?[^\n]*|@[A-Za-z_]\w*"#
            rules = [
                (.comment, slashComments),
                (.string, strings),
                (.preprocessor, preproc),
                (.keyword, wordsPattern(kw)),
                (.number, numberPattern)
            ]
        default:
            return nil
        }

        let pattern = rules.map { "(\($0.1))" }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        return SyntaxRegexCache.CompiledLanguage(regex: regex, kinds: rules.map(\.0))
    }
}
