import Foundation
import Observation

/// One flattened row of the property-list tree.
public struct PlistTreeRow: Identifiable, Sendable, Equatable {
    public let id: String
    public let depth: Int
    public let path: [PlistPathSegment]
    public let key: PlistPathSegment?
    public let value: PlistValue
    public let isProtected: Bool

    public init(
        id: String,
        depth: Int,
        path: [PlistPathSegment],
        key: PlistPathSegment?,
        value: PlistValue,
        isProtected: Bool
    ) {
        self.id = id
        self.depth = depth
        self.path = path
        self.key = key
        self.value = value
        self.isProtected = isProtected
    }

    public var displayKey: String {
        guard let key else { return "Root" }
        if case .index(let index) = key { return "[\(index)]" }
        return key.displayString
    }

    public var pathText: String {
        path.isEmpty ? "Root" : path.map(\.displayString).joined(separator: " › ")
    }
}

/// property-list editor.
///
/// Decoding, editing, searching and format-preserving serialization all go through
/// `DocumentCodec`. OpenStep, scalar roots, UID nodes, truncated input and parse failures
/// stay read-only with the reason shown.
@MainActor
@Observable
public final class PlistEditorModel {
    public static let maxSearchMatches = PlistSearchSession.defaultMaxMatches
    public static let xmlViewByteLimit = 16 * 1024 * 1024

    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var snapshot: PlistDocumentSnapshot?
    public private(set) var baselineRoot: PlistValue?
    public private(set) var draftRoot: PlistValue?
    public private(set) var rows: [PlistTreeRow] = []
    public private(set) var readOnlyReason: String?
    public private(set) var xmlView: PlistXMLViewResult = .none
    public private(set) var lastEditFailure: String?

    public var searchQuery = ""
    public private(set) var searchResult: PlistSearchResult?
    public private(set) var searchMessage: String?

    public let controller = EditorDraftController()

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public var isReadOnly: Bool { readOnlyReason != nil }

    public var formatName: String { snapshot?.format.displayName ?? "" }

    public var canEdit: Bool { !isReadOnly && draftRoot != nil }

    // MARK: - Load

    public func load() async {
        isLoading = true
        loadFailure = nil
        lastEditFailure = nil
        defer { isLoading = false }

        do {
            let loaded = try services.documentCodec.loadPlist(at: target.url)
            snapshot = loaded
            baselineRoot = loaded.root
            draftRoot = loaded.root
            readOnlyReason = Self.readOnlyReason(for: loaded)
            rebuildRows()
            xmlView = services.documentCodec.xmlView(
                for: try Data(contentsOf: target.url, options: .uncached),
                xmlLimit: Self.xmlViewByteLimit
            )
            controller.reset()
            controller.markBaseline()
        } catch {
            snapshot = nil
            baselineRoot = nil
            draftRoot = nil
            rows = []
            xmlView = .none
            readOnlyReason = nil
            loadFailure = editorErrorText(error)
        }
    }

    static func readOnlyReason(for snapshot: PlistDocumentSnapshot) -> String? {
        if !snapshot.format.isWritable {
            return String(
                format: NSLocalizedString("editor.plist.readonly.format", comment: ""),
                snapshot.format.displayName
            )
        }
        if !snapshot.root.isContainer {
            return NSLocalizedString("editor.plist.readonly.scalar_root", comment: "")
        }
        if Self.containsUID(snapshot.root) {
            return NSLocalizedString("editor.plist.readonly.uid", comment: "")
        }
        if snapshot.isReadOnly {
            return NSLocalizedString("editor.plist.readonly.unsupported", comment: "")
        }
        return nil
    }

    static func containsUID(_ value: PlistValue) -> Bool {
        switch value {
        case .keyedArchiveUID:
            return true
        case .array(let items):
            return items.contains { containsUID($0) }
        case .dictionary(let dict):
            return dict.values.contains { containsUID($0) }
        default:
            return false
        }
    }

    // MARK: - Edits

    public func apply(operation: PlistEditOperation) {
        guard canEdit, !controller.isApplying, let current = draftRoot else {
            lastEditFailure = controller.isApplying
                ? NSLocalizedString("editor.commit.in_progress", comment: "")
                : (readOnlyReason ?? NSLocalizedString("editor.plist.error.not_editable", comment: ""))
            return
        }
        do {
            let updated = try services.documentCodec.applyPlistEdits([operation], to: current)
            draftRoot = updated
            lastEditFailure = nil
            rebuildRows()
            controller.markDraftChanged()
        } catch {
            // The draft is untouched; the engine's own reason is shown.
            lastEditFailure = editorErrorText(error)
        }
    }

    public func setValue(_ value: PlistValue, at path: [PlistPathSegment]) {
        apply(operation: .setValue(path: path, value: value))
    }

    public func remove(at path: [PlistPathSegment]) {
        apply(operation: .remove(path: path))
    }

    public func renameKey(parentPath: [PlistPathSegment], oldKey: String, newKey: String) {
        apply(operation: .renameKey(parentPath: parentPath, oldKey: oldKey, newKey: newKey))
    }

    public func appendArrayItem(parentPath: [PlistPathSegment], value: PlistValue) {
        apply(operation: .appendArrayItem(parentPath: parentPath, value: value))
    }

    public func moveArrayItem(parentPath: [PlistPathSegment], from: Int, to: Int) {
        apply(operation: .moveArrayItem(parentPath: parentPath, from: from, to: to))
    }

    public func addDictionaryChild(parentPath: [PlistPathSegment], key: String, value: PlistValue) {
        guard !key.isEmpty else {
            lastEditFailure = NSLocalizedString("editor.plist.error.empty_key", comment: "")
            return
        }
        // Adding must never silently overwrite an existing key.
        if let draftRoot,
           case .dictionary(let dict)? = Self.value(at: parentPath, in: draftRoot),
           dict[key] != nil {
            lastEditFailure = String(
                format: NSLocalizedString("editor.plist.rename.duplicate", comment: ""),
                key
            )
            return
        }
        apply(operation: .setValue(path: parentPath + [.key(key)], value: value))
    }

    private static func value(at path: [PlistPathSegment], in root: PlistValue) -> PlistValue? {
        var node = root
        for segment in path {
            switch (node, segment) {
            case (.dictionary(let dict), .key(let key)):
                guard let next = dict[key] else { return nil }
                node = next
            case (.array(let items), .index(let index)):
                guard items.indices.contains(index) else { return nil }
                node = items[index]
            default:
                return nil
            }
        }
        return node
    }

    public func toggleBoolean(at path: [PlistPathSegment], current: Bool) {
        setValue(.boolean(!current), at: path)
    }

    public func discard() async {
        guard controller.isDirty, !controller.isApplying, let baselineRoot else { return }
        draftRoot = baselineRoot
        lastEditFailure = nil
        rebuildRows()
        controller.failureMessage = nil
        controller.successMessage = nil
        controller.markBaseline()
    }

    public func apply() async {
        guard controller.canApply, canEdit, let draftRoot, let snapshot else { return }
        let value = draftRoot
        let expectedGeneration = snapshot.sourceGeneration

        await controller.commit({
            let result = try await PrivilegedDirectoryAccess.withAncestorLease(
                forFileAt: target.url,
                isInsideDocuments: target.isInsideDocuments
            ) {
                try await services.documentCodec.savePlist(
                    value,
                    format: snapshot.format,
                    to: target.url,
                    expectedGeneration: expectedGeneration,
                    context: target.writeContext(note: "Property list save"),
                    writer: services.journalBridge
                )
            }
            return result.receipt
        }, reopen: { [weak self] in
            guard let self else { return }
            let reread = try services.documentCodec.loadPlist(at: target.url)
            guard reread.root == value else {
                throw EditorError.verificationFailed(
                    "The saved property list did not match the applied tree on reread."
                )
            }
            self.snapshot = reread
            baselineRoot = reread.root
            if self.draftRoot == value {
                self.draftRoot = reread.root
            }
            readOnlyReason = Self.readOnlyReason(for: reread)
            rebuildRows()
        })
    }

    // MARK: - Search

    public func runSearch() {
        guard let draftRoot else { return }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchResult = nil
            searchMessage = nil
            return
        }
        let result = services.documentCodec.searchPlist(draftRoot, query: query, maxMatches: Self.maxSearchMatches)
        searchResult = result
        if result.matches.isEmpty {
            searchMessage = NSLocalizedString("editor.plist.search.none", comment: "")
        } else if result.isLimited {
            searchMessage = String(
                format: NSLocalizedString("editor.plist.search.limited", comment: ""),
                result.matches.count,
                Self.maxSearchMatches
            )
        } else {
            searchMessage = String(
                format: NSLocalizedString("editor.plist.search.count", comment: ""),
                result.matches.count
            )
        }
    }

    public func clearSearch() {
        searchQuery = ""
        searchResult = nil
        searchMessage = nil
    }

    // MARK: - Rows

    private func rebuildRows() {
        guard let draftRoot else {
            rows = []
            return
        }
        var built: [PlistTreeRow] = []
        var counter = 0
        Self.appendRows(
            value: draftRoot,
            key: nil,
            path: [],
            depth: 0,
            into: &built,
            counter: &counter
        )
        rows = built
    }

    private static func appendRows(
        value: PlistValue,
        key: PlistPathSegment?,
        path: [PlistPathSegment],
        depth: Int,
        into rows: inout [PlistTreeRow],
        counter: inout Int
    ) {
        counter += 1
        let id = "\(counter)|" + path.map(\.displayString).joined(separator: "/")
        rows.append(
            PlistTreeRow(
                id: id,
                depth: depth,
                path: path,
                key: key,
                value: value,
                isProtected: { if case .keyedArchiveUID = value { return true } else { return false } }()
            )
        )
        switch value {
        case .array(let items):
            for (index, item) in items.enumerated() {
                appendRows(
                    value: item,
                    key: .index(index),
                    path: path + [.index(index)],
                    depth: depth + 1,
                    into: &rows,
                    counter: &counter
                )
            }
        case .dictionary(let dict):
            let ordered = dict.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for name in ordered {
                guard let child = dict[name] else { continue }
                appendRows(
                    value: child,
                    key: .key(name),
                    path: path + [.key(name)],
                    depth: depth + 1,
                    into: &rows,
                    counter: &counter
                )
            }
        default:
            break
        }
    }
}

// MARK: - Value building with real validation

public enum PlistValueDraftKind: String, CaseIterable, Sendable, Hashable, Identifiable {
    case string
    case integer
    case real
    case boolean
    case date
    case data
    case array
    case dictionary

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .string: return "editor.plist.kind.string"
        case .integer: return "editor.plist.kind.integer"
        case .real: return "editor.plist.kind.real"
        case .boolean: return "editor.plist.kind.boolean"
        case .date: return "editor.plist.kind.date"
        case .data: return "editor.plist.kind.data"
        case .array: return "editor.plist.kind.array"
        case .dictionary: return "editor.plist.kind.dictionary"
        }
    }

    public init?(existing value: PlistValue) {
        switch value {
        case .string: self = .string
        case .integer, .unsignedInteger: self = .integer
        case .real: self = .real
        case .boolean: self = .boolean
        case .date: self = .date
        case .data: self = .data
        case .array: self = .array
        case .dictionary: self = .dictionary
        case .keyedArchiveUID: return nil
        }
    }
}

public struct PlistValueDraft: Sendable, Equatable {
    public var kind: PlistValueDraftKind
    public var text: String
    public var booleanValue: Bool

    public init(kind: PlistValueDraftKind, text: String = "", booleanValue: Bool = false) {
        self.kind = kind
        self.text = text
        self.booleanValue = booleanValue
    }

    public init(existing value: PlistValue) {
        self.kind = PlistValueDraftKind(existing: value) ?? .string
        switch value {
        case .string(let string):
            self.text = string
            self.booleanValue = false
        case .integer(let integer):
            self.text = String(integer)
            self.booleanValue = false
        case .unsignedInteger(let unsigned):
            self.text = String(unsigned)
            self.booleanValue = false
        case .real(let double):
            self.text = String(double)
            self.booleanValue = false
        case .boolean(let flag):
            self.text = ""
            self.booleanValue = flag
        case .date(let date):
            self.text = DocumentCodec.formatPlistDate(date)
            self.booleanValue = false
        case .data(let data):
            self.text = data.map { String(format: "%02x", $0) }.joined()
            self.booleanValue = false
        case .array, .dictionary, .keyedArchiveUID:
            self.text = ""
            self.booleanValue = false
        }
    }

    /// Builds a real `PlistValue`, or throws with the reason the input was rejected.
    public func makeValue() throws -> PlistValue {
        switch kind {
        case .string:
            guard DocumentCodec.isStringInputWithinLimit(text) else {
                throw EditorError.invalidInput(
                    "Text values are limited to \(DocumentCodec.maxStringInputCharacters) characters."
                )
            }
            return .string(text)
        case .integer:
            guard let parsed = DocumentCodec.parsePlistInteger(text) else {
                throw EditorError.invalidInput("\"\(text)\" is not a whole number in the Int64…UInt64 range.")
            }
            return parsed
        case .real:
            guard let parsed = DocumentCodec.parsePlistReal(text) else {
                throw EditorError.invalidInput("\"\(text)\" is not a finite real number.")
            }
            return .real(parsed)
        case .boolean:
            return .boolean(booleanValue)
        case .date:
            guard let parsed = DocumentCodec.parsePlistDate(text) else {
                throw EditorError.invalidInput("\"\(text)\" is not an ISO 8601 date.")
            }
            return .date(parsed)
        case .data:
            guard DocumentCodec.isDataInputWithinLimit(text) else {
                throw EditorError.invalidInput(
                    "Data input is limited to \(DocumentCodec.maxDataInputCharacters) characters."
                )
            }
            let trimmed = text.filter { !$0.isWhitespace }
            guard trimmed.count % 2 == 0 else {
                throw EditorError.invalidInput("Data must be an even number of hexadecimal digits.")
            }
            var bytes = Data()
            bytes.reserveCapacity(trimmed.count / 2)
            var index = trimmed.startIndex
            while index < trimmed.endIndex {
                let next = trimmed.index(index, offsetBy: 2)
                guard let byte = UInt8(trimmed[index..<next], radix: 16) else {
                    throw EditorError.invalidInput("\"\(trimmed[index..<next])\" is not a hexadecimal byte.")
                }
                bytes.append(byte)
                index = next
            }
            guard bytes.count <= DocumentCodec.maxDataBytes else {
                throw EditorError.sizeLimitExceeded(limitBytes: DocumentCodec.maxDataBytes, actualBytes: bytes.count)
            }
            return .data(bytes)
        case .array:
            return .array([])
        case .dictionary:
            return .dictionary([:])
        }
    }
}
