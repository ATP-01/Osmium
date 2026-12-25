//
//  DocumentCodecModels.swift
//  Osmium
//
//  Domain models for Plist editing/search, semantically lossless text saving,
//  and syntax tokenization.
//

import CoreFoundation
import Foundation

public enum PlistFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case xml
    case binary
    case openStep
    case unknown

    public var isWritable: Bool {
        self == .xml || self == .binary
    }

    public var displayName: String {
        switch self {
        case .xml: return "XML"
        case .binary: return "Binary"
        case .openStep: return "OpenStep"
        case .unknown: return "Unknown"
        }
    }

    public var foundationFormat: PropertyListSerialization.PropertyListFormat? {
        switch self {
        case .xml: return .xml
        case .binary: return .binary
        case .openStep: return .openStep
        case .unknown: return nil
        }
    }

    public init(foundationFormat: PropertyListSerialization.PropertyListFormat) {
        switch foundationFormat {
        case .xml: self = .xml
        case .binary: self = .binary
        case .openStep: self = .openStep
        @unknown default: self = .unknown
        }
    }
}

/// Immutable wrapper preserving opaque `CFKeyedArchiverUID` leaves across
/// property-list decode/edit/re-serialize round-trips.
public final class PlistKeyedArchiveUID: @unchecked Sendable, Hashable {
    public let rawObject: AnyObject
    public let debugSummary: String

    public init?(rawObject: AnyObject) {
        guard Self.isKeyedArchiveUID(rawObject) else { return nil }
        self.rawObject = rawObject
        self.debugSummary = Self.describe(rawObject)
    }

    public static func isKeyedArchiveUID(_ object: AnyObject) -> Bool {
        let className = NSStringFromClass(type(of: object))
        guard className == "__NSCFType" || className.contains("KeyedArchiverUID") else {
            return false
        }
        return describe(object).hasPrefix("<CFKeyedArchiverUID ")
    }

    private static func describe(_ object: AnyObject) -> String {
        if let cfDesc = CFCopyDescription(object as CFTypeRef) as String? {
            return cfDesc
        }
        return String(describing: object)
    }

    public static func == (lhs: PlistKeyedArchiveUID, rhs: PlistKeyedArchiveUID) -> Bool {
        CFEqual(lhs.rawObject as CFTypeRef, rhs.rawObject as CFTypeRef)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(rawObject as CFTypeRef))
    }
}

public enum EditorPlistValueKind: String, Codable, Sendable, Hashable, CaseIterable {
    case string
    case integer
    case unsignedInteger
    case real
    case boolean
    case date
    case data
    case array
    case dictionary
    case keyedArchiveUID
}

/// Lossless property-list value tree distinguishing Boolean, signed Int64,
/// unsigned UInt64 (> Int64.max), Real Double, fractional Date, Data, containers,
/// and opaque `CFKeyedArchiverUID` references.
public indirect enum PlistValue: Sendable, Equatable {
    case string(String)
    case integer(Int64)
    case unsignedInteger(UInt64)
    case real(Double)
    case boolean(Bool)
    case date(Date)
    case data(Data)
    case array([PlistValue])
    case dictionary([String: PlistValue])
    case keyedArchiveUID(PlistKeyedArchiveUID)

    public var kind: EditorPlistValueKind {
        switch self {
        case .string: return .string
        case .integer: return .integer
        case .unsignedInteger: return .unsignedInteger
        case .real: return .real
        case .boolean: return .boolean
        case .date: return .date
        case .data: return .data
        case .array: return .array
        case .dictionary: return .dictionary
        case .keyedArchiveUID: return .keyedArchiveUID
        }
    }

    public var isContainer: Bool {
        switch self {
        case .array, .dictionary: return true
        default: return false
        }
    }
}

public enum PlistPathSegment: Sendable, Hashable {
    case key(String)
    case index(Int)

    public var displayString: String {
        switch self {
        case .key(let k): return k
        case .index(let i): return "\(i)"
        }
    }
}

/// Patch action preserving missing keys: `.keepUnchanged` never synthesizes an
/// absent key; `.set` writes an explicit value; `.remove` deletes only if present.
public enum PlistPatchAction: Sendable, Equatable {
    case keepUnchanged
    case set(PlistValue)
    case remove
}

public enum PlistEditOperation: Sendable, Equatable {
    case setValue(path: [PlistPathSegment], value: PlistValue)
    case remove(path: [PlistPathSegment])
    case renameKey(parentPath: [PlistPathSegment], oldKey: String, newKey: String)
    case appendArrayItem(parentPath: [PlistPathSegment], value: PlistValue)
    case moveArrayItem(parentPath: [PlistPathSegment], from: Int, to: Int)
    case patchDictionary(path: [PlistPathSegment], updates: [String: PlistPatchAction])
}

public struct PlistDocumentSnapshot: Sendable, Equatable {
    public let root: PlistValue
    public let format: PlistFormat
    public let isReadOnly: Bool
    public let sourceGeneration: FileGenerationStamp?
    public let sourceSHA256: String

    public init(
        root: PlistValue,
        format: PlistFormat,
        isReadOnly: Bool,
        sourceGeneration: FileGenerationStamp?,
        sourceSHA256: String
    ) {
        self.root = root
        self.format = format
        self.isReadOnly = isReadOnly
        self.sourceGeneration = sourceGeneration
        self.sourceSHA256 = sourceSHA256
    }
}

public enum PlistXMLViewResult: Sendable, Equatable {
    case none
    case editable(xml: String, format: PlistFormat)
    case readOnlyFractionalDates(xml: String, format: PlistFormat)
}

public struct PlistSearchMatch: Sendable, Equatable {
    public let path: [PlistPathSegment]
    public let key: PlistPathSegment
    public let value: PlistValue

    public init(path: [PlistPathSegment], key: PlistPathSegment, value: PlistValue) {
        self.path = path
        self.key = key
        self.value = value
    }

    public var fullPath: [PlistPathSegment] {
        path + [key]
    }
}

public struct PlistSearchResult: Sendable, Equatable {
    public let matches: [PlistSearchMatch]
    public let isFinished: Bool
    public let isLimited: Bool

    public init(matches: [PlistSearchMatch], isFinished: Bool, isLimited: Bool) {
        self.matches = matches
        self.isFinished = isFinished
        self.isLimited = isLimited
    }
}

public enum TextLineEnding: String, Codable, Sendable, Hashable {
    case lf
    case crlf
    case cr
    case mixed
    case none

    public var separator: String {
        switch self {
        case .lf, .mixed, .none: return "\n"
        case .crlf: return "\r\n"
        case .cr: return "\r"
        }
    }
}

public enum TextEncodingKind: String, Codable, Sendable, Hashable {
    case utf8
    case utf16LittleEndian
    case utf16BigEndian
    case isoLatin1
}

public struct TextDocumentMetadata: Codable, Sendable, Hashable {
    public let encoding: TextEncodingKind
    public let hasBOM: Bool
    public let lineEnding: TextLineEnding
    public let hasTrailingNewline: Bool
    public let isTruncated: Bool
    public let originalByteCount: Int
    public let originalSHA256: String

    public init(
        encoding: TextEncodingKind,
        hasBOM: Bool,
        lineEnding: TextLineEnding,
        hasTrailingNewline: Bool,
        isTruncated: Bool,
        originalByteCount: Int,
        originalSHA256: String
    ) {
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.lineEnding = lineEnding
        self.hasTrailingNewline = hasTrailingNewline
        self.isTruncated = isTruncated
        self.originalByteCount = originalByteCount
        self.originalSHA256 = originalSHA256
    }
}

public struct DecodedTextDocument: Sendable, Equatable {
    public let text: String
    public let metadata: TextDocumentMetadata
    public let syntaxLanguage: String?

    public init(text: String, metadata: TextDocumentMetadata, syntaxLanguage: String?) {
        self.text = text
        self.metadata = metadata
        self.syntaxLanguage = syntaxLanguage
    }
}

public enum SyntaxTokenKind: UInt8, Codable, Sendable, Hashable {
    case comment = 1
    case string = 2
    case key = 3
    case keyword = 4
    case number = 5
    case tag = 6
    case attribute = 7
    case preprocessor = 8
}

public struct SyntaxToken: Sendable, Equatable, Hashable {
    public let utf16Location: Int
    public let utf16Length: Int
    public let kind: SyntaxTokenKind

    public init(utf16Location: Int, utf16Length: Int, kind: SyntaxTokenKind) {
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.kind = kind
    }

    public var nsRange: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }
}

public protocol DocumentCodecProtocol: Sendable {
    func decodePlist(from data: Data, sourceGeneration: FileGenerationStamp?) throws -> PlistDocumentSnapshot
    func encodePlist(_ value: PlistValue, format: PlistFormat) throws -> Data
    func applyPlistEdits(_ operations: [PlistEditOperation], to root: PlistValue) throws -> PlistValue
    func xmlView(for data: Data, xmlLimit: Int) -> PlistXMLViewResult
    func searchPlist(_ container: PlistValue, query: String, maxMatches: Int) -> PlistSearchResult

    func decodeText(
        from data: Data,
        fileName: String,
        previewByteLimit: Int?,
        allowLossyLatin1Fallback: Bool
    ) throws -> DecodedTextDocument
    func encodeText(_ text: String, preserving metadata: TextDocumentMetadata) throws -> Data

    func detectSyntaxLanguage(fileName: String, text: String?) -> String?
    func tokenizeSyntax(text: String, language: String, isCancelled: (@Sendable () -> Bool)?) -> [SyntaxToken]?
}
