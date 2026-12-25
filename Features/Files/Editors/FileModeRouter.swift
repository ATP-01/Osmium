//
//  FileModeRouter.swift
//  Osmium
//
//  mode routing: picks the viewer/editor from the real file header, extension and
//  encoding. Detection never guesses past what it read: a head-only decision is
//  reported as a truncated preview, and the viewer decides read-only from that.
//

import Darwin
import Foundation

public enum EditorOpenMode: String, CaseIterable, Sendable, Hashable, Identifiable {
    case auto
    case text
    case json
    case plist
    case hex
    case sqlite
    case machO
    case image
    case media
    case quickLook
    case inspector

    public var id: String { rawValue }

    /// Modes offered by the explicit "Open As" menu.
    public static var manualChoices: [EditorOpenMode] {
        [.text, .json, .plist, .hex, .sqlite, .machO, .image, .media, .quickLook, .inspector]
    }

    public var titleKey: String {
        switch self {
        case .auto: return "editor.mode.auto"
        case .text: return "editor.mode.text"
        case .json: return "editor.mode.json"
        case .plist: return "editor.mode.plist"
        case .hex: return "editor.mode.hex"
        case .sqlite: return "editor.mode.sqlite"
        case .machO: return "editor.mode.machO"
        case .image: return "editor.mode.image"
        case .media: return "editor.mode.media"
        case .quickLook: return "editor.mode.quickLook"
        case .inspector: return "editor.mode.inspector"
        }
    }

    public var systemImage: String {
        switch self {
        case .auto: return "wand.and.stars"
        case .text: return "doc.text"
        case .json: return "curlybraces"
        case .plist: return "list.bullet.indent"
        case .hex: return "number.square"
        case .sqlite: return "cylinder.split.1x2"
        case .machO: return "cpu"
        case .image: return "photo"
        case .media: return "play.rectangle"
        case .quickLook: return "eye"
        case .inspector: return "info.circle"
        }
    }
}

public enum FileModeReason: String, Sendable, Hashable {
    case sqliteHeader
    case binaryPlistHeader
    case xmlPlistHeader
    case machOHeader
    case imageHeader
    case mediaExtension
    case jsonExtension
    case jsonContent
    case utf8Text
    case oversizedText
    case binaryContent
    case emptyFile
    case requestedMode

    public var messageKey: String {
        switch self {
        case .sqliteHeader: return "editor.detect.sqlite_header"
        case .binaryPlistHeader: return "editor.detect.binary_plist"
        case .xmlPlistHeader: return "editor.detect.xml_plist"
        case .machOHeader: return "editor.detect.macho"
        case .imageHeader: return "editor.detect.image"
        case .mediaExtension: return "editor.detect.media_extension"
        case .jsonExtension: return "editor.detect.json_extension"
        case .jsonContent: return "editor.detect.json_content"
        case .utf8Text: return "editor.detect.utf8_text"
        case .oversizedText: return "editor.detect.oversized_text"
        case .binaryContent: return "editor.detect.binary"
        case .emptyFile: return "editor.detect.empty"
        case .requestedMode: return "editor.detect.requested"
        }
    }
}

public struct FileModeSuggestion: Sendable, Equatable {
    public let mode: EditorOpenMode
    public let reason: FileModeReason
    public let detectedKind: DetectedFileKind
    public let fileSize: UInt64
    /// True when only the head of an oversized file was inspected.
    public let isHeadOnly: Bool
    /// True when the whole file is valid UTF-8 text at or below the editable limit.
    public let isEditableText: Bool

    public init(
        mode: EditorOpenMode,
        reason: FileModeReason,
        detectedKind: DetectedFileKind,
        fileSize: UInt64,
        isHeadOnly: Bool,
        isEditableText: Bool
    ) {
        self.mode = mode
        self.reason = reason
        self.detectedKind = detectedKind
        self.fileSize = fileSize
        self.isHeadOnly = isHeadOnly
        self.isEditableText = isEditableText
    }
}

public struct FileModeRouter: Sendable {
    /// Files at or below this size are inspected in full before choosing text vs binary.
    public static let fullInspectLimit = 4_000_000
    public static let headByteCount = 64 * 1024

    public init() {}

    /// Routes a real file. Any access failure propagates unchanged so an unsupported or
    /// private root shows its actual error instead of a substituted path.
    public func detect(at url: URL) throws -> FileModeSuggestion {
        let canonical = POSIXFileIO.canonicalVarURL(url)
        let generation = try POSIXFileIO.captureGeneration(at: canonical)
        let fd = try POSIXFileIO.openRegularForReading(at: canonical)
        defer { Darwin.close(fd) }

        let headLength = Int(min(generation.size, UInt64(Self.headByteCount)))
        let head = try POSIXFileIO.preadRange(
            fd: fd,
            offset: 0,
            length: headLength,
            requireExactLength: true
        )
        let afterHead = try POSIXFileIO.captureGeneration(fd: fd, pathForError: canonical.path)
        guard afterHead == generation else {
            throw EditorError.generationChanged("The file changed while it was being inspected. Open it again.")
        }

        if generation.size <= UInt64(Self.fullInspectLimit) {
            let full = try POSIXFileIO.preadRange(
                fd: fd,
                offset: 0,
                length: Int(generation.size),
                requireExactLength: true
            )
            let afterFull = try POSIXFileIO.captureGeneration(fd: fd, pathForError: canonical.path)
            guard afterFull == generation else {
                throw EditorError.generationChanged("The file changed while it was being inspected. Open it again.")
            }
            return Self.route(
                head: head,
                full: full,
                fileName: canonical.lastPathComponent,
                fileSize: generation.size
            )
        }

        return Self.route(
            head: head,
            full: nil,
            fileName: canonical.lastPathComponent,
            fileSize: generation.size
        )
    }

    /// Pure routing decision used by `detect(at:)` and by tests.
    public static func route(
        head: Data,
        full: Data?,
        fileName: String,
        fileSize: UInt64
    ) -> FileModeSuggestion {
        let ext = (fileName as NSString).pathExtension.lowercased()

        if SQLiteFamilyManager.isSQLiteHeader(head) {
            return FileModeSuggestion(
                mode: .sqlite,
                reason: .sqliteHeader,
                detectedKind: .sqlite,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        if head.count >= 8, head.prefix(7).elementsEqual("bplist0".utf8) {
            return FileModeSuggestion(
                mode: .plist,
                reason: .binaryPlistHeader,
                detectedKind: .binaryPlist,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        if MachOParser.isMachO(head) {
            return FileModeSuggestion(
                mode: .machO,
                reason: .machOHeader,
                detectedKind: .machO,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        if Self.hasImageSignature(head) {
            return FileModeSuggestion(
                mode: .image,
                reason: .imageHeader,
                detectedKind: .media,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        if MediaReader.opensAsMediaByDefault(fileName: fileName) {
            return FileModeSuggestion(
                mode: .media,
                reason: .mediaExtension,
                detectedKind: .media,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        if Self.looksLikeXMLPlist(head) {
            return FileModeSuggestion(
                mode: .plist,
                reason: .xmlPlistHeader,
                detectedKind: .xmlPlist,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: false
            )
        }

        let inspected = full ?? head
        let isHeadOnly = full == nil

        if inspected.isEmpty {
            return FileModeSuggestion(
                mode: .text,
                reason: .emptyFile,
                detectedKind: .text,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: true
            )
        }

        let isText = Self.isDecodableUTF8Text(inspected)

        if isText, Self.jsonExtensions.contains(ext) {
            let editable = Self.isEditableText(full: full, fileSize: fileSize)
            return FileModeSuggestion(
                mode: editable ? .json : .text,
                reason: editable ? .jsonExtension : .oversizedText,
                detectedKind: .text,
                fileSize: fileSize,
                isHeadOnly: isHeadOnly,
                isEditableText: editable
            )
        }

        if isText, let full, Self.isJSONDocument(full) {
            return FileModeSuggestion(
                mode: .json,
                reason: .jsonContent,
                detectedKind: .text,
                fileSize: fileSize,
                isHeadOnly: false,
                isEditableText: true
            )
        }

        if isText {
            let editable = !isHeadOnly && fileSize <= UInt64(fullInspectLimit)
            return FileModeSuggestion(
                mode: .text,
                reason: editable ? .utf8Text : .oversizedText,
                detectedKind: .text,
                fileSize: fileSize,
                isHeadOnly: isHeadOnly,
                isEditableText: editable
            )
        }

        return FileModeSuggestion(
            mode: .hex,
            reason: .binaryContent,
            detectedKind: .binary,
            fileSize: fileSize,
            isHeadOnly: isHeadOnly,
            isEditableText: false
        )
    }

    // MARK: - Sniffing helpers

    public static let jsonExtensions: Set<String> = [
        "json", "jsonc", "json5", "geojson", "webmanifest", "har", "ipynb"
    ]

    static func isDecodableUTF8Text(_ data: Data) -> Bool {
        guard !data.contains(0) else { return false }
        let trimmed = DocumentCodec.utf8Prefix(data, limit: data.count)
        return String(data: trimmed, encoding: .utf8) != nil
    }

    static func isEditableText(full: Data?, fileSize: UInt64) -> Bool {
        guard let full, fileSize <= UInt64(fullInspectLimit) else { return false }
        return isDecodableUTF8Text(full)
    }

    static func isJSONDocument(_ data: Data) -> Bool {
        guard isDecodableUTF8Text(data) else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil
    }

    /// Requires an actual `<plist` element: a generic `<?xml` document stays text.
    static func looksLikeXMLPlist(_ head: Data) -> Bool {
        guard !head.isEmpty else { return false }
        guard let text = String(data: DocumentCodec.utf8Prefix(head, limit: head.count), encoding: .utf8) else {
            return false
        }
        let scan = text.prefix(16 * 1024)
        return scan.range(of: "<plist", options: [.caseInsensitive]) != nil
            || scan.range(of: "<!DOCTYPE plist", options: [.caseInsensitive]) != nil
    }

    static func hasImageSignature(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(16))
        guard bytes.count >= 4 else { return false }

        func matches(_ signature: [UInt8]) -> Bool {
            guard bytes.count >= signature.count else { return false }
            for (index, value) in signature.enumerated() where bytes[index] != value {
                return false
            }
            return true
        }

        if matches([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true } // PNG
        if matches([0xFF, 0xD8, 0xFF]) { return true } // JPEG
        if matches(Array("GIF87a".utf8)) || matches(Array("GIF89a".utf8)) { return true }
        if matches(Array("II*\0".utf8)) || matches(Array("MM\0*".utf8)) { return true } // TIFF
        if matches(Array("BM".utf8)), head.count > 6 { return true } // BMP
        if bytes.count >= 12,
           matches(Array("RIFF".utf8)),
           Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return true
        }
        // ISO base media: `ftyp` at offset 4 with an image brand.
        if bytes.count >= 12, Array(bytes[4..<8]) == Array("ftyp".utf8) {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            let imageBrands: Set<String> = ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis"]
            return imageBrands.contains(brand)
        }
        return false
    }
}
