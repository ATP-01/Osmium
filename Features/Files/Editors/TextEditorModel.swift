import Foundation
import Observation

/// text viewer/editor.
///
/// Loads through `DocumentCodec` so encoding, BOM, line endings and the truncated-preview
/// flag survive a save. Editable only for complete UTF-8 at or below 4,000,000 bytes;
/// anything else stays read-only and says why.
@MainActor
@Observable
public final class TextEditorModel {
    public static let maxEditableBytes = DocumentFileService.maxEditableTextBytes

    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var document: DecodedTextDocument?
    public private(set) var generation: FileGenerationStamp?
    public private(set) var baselineText = ""
    public var draftText = ""
    public private(set) var readOnlyReason: String?

    public let controller = EditorDraftController()

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public var isReadOnly: Bool { readOnlyReason != nil }

    public var byteCount: Int { draftText.utf8.count }

    public var encodingDescription: String {
        guard let metadata = document?.metadata else { return "" }
        let encoding: String
        switch metadata.encoding {
        case .utf8: encoding = "UTF-8"
        case .utf16LittleEndian: encoding = "UTF-16LE"
        case .utf16BigEndian: encoding = "UTF-16BE"
        case .isoLatin1: encoding = "ISO Latin-1"
        }
        return metadata.hasBOM ? "\(encoding) · BOM" : encoding
    }

    public var lineEndingDescription: String {
        guard let metadata = document?.metadata else { return "" }
        switch metadata.lineEnding {
        case .lf: return "LF"
        case .crlf: return "CRLF"
        case .cr: return "CR"
        case .mixed: return NSLocalizedString("editor.text.line_ending.mixed", comment: "")
        case .none: return NSLocalizedString("editor.text.line_ending.none", comment: "")
        }
    }

    public func load() async {
        isLoading = true
        loadFailure = nil
        defer { isLoading = false }

        do {
            let loaded = try services.documentCodec.loadText(at: target.url)
            document = loaded.document
            generation = loaded.generation
            baselineText = loaded.document.text
            draftText = loaded.document.text
            readOnlyReason = Self.readOnlyReason(for: loaded.document)
            controller.reset()
            controller.markBaseline()
        } catch {
            document = nil
            generation = nil
            readOnlyReason = nil
            loadFailure = editorErrorText(error)
        }
    }

    static func readOnlyReason(for document: DecodedTextDocument) -> String? {
        let metadata = document.metadata
        if metadata.isTruncated {
            return NSLocalizedString("editor.text.readonly.truncated", comment: "")
        }
        if metadata.encoding != .utf8 {
            return String(
                format: NSLocalizedString("editor.text.readonly.encoding", comment: ""),
                metadata.encoding.rawValue
            )
        }
        if Int64(metadata.originalByteCount) > maxEditableBytes {
            return String(
                format: NSLocalizedString("editor.text.readonly.too_large", comment: ""),
                ByteFormatter.format(Int64(metadata.originalByteCount)),
                ByteFormatter.format(maxEditableBytes)
            )
        }
        return nil
    }

    public func setDraft(_ text: String) {
        guard !isReadOnly, !controller.isApplying else { return }
        guard text != draftText else { return }
        draftText = text
        controller.markDraftChanged()
    }

    public func discard() async {
        guard controller.isDirty, !controller.isApplying else { return }
        draftText = baselineText
        controller.failureMessage = nil
        controller.successMessage = nil
        controller.markBaseline()
    }

    public func apply() async {
        guard controller.canApply,
              !isReadOnly,
              let metadata = document?.metadata,
              let expectedGeneration = generation
        else { return }

        let text = draftText
        let url = target.url
        let context = target.writeContext(note: "Text document save")
        let codec = services.documentCodec
        let bridge = services.journalBridge

        let insideDocuments = target.isInsideDocuments
        await controller.commit({
            let encoded = try codec.encodeText(text, preserving: metadata)
            guard Int64(encoded.count) <= Self.maxEditableBytes else {
                throw OsmiumError.fileTooLargeForTextEditing(
                    bytes: Int64(encoded.count),
                    limit: Self.maxEditableBytes
                )
            }
            // Renew the ancestor lease right before writing: the directory
            // lease held by the browser may have expired while editing.
            let result = try await PrivilegedDirectoryAccess.withAncestorLease(
                forFileAt: url,
                isInsideDocuments: insideDocuments
            ) {
                try await bridge.saveDocumentData(
                    encoded,
                    to: url,
                    expectedGeneration: expectedGeneration,
                    context: context
                )
            }
            // Move the baseline now that the save landed, so a reopen
            // failure does not leave a stale generation behind.
            self.generation = result.generation
            self.baselineText = text
            return result.receipt
        }, reopen: { [weak self] in
            guard let self else { return }
            let reread = try self.services.documentCodec.loadText(at: url)
            guard reread.document.text == text else {
                throw EditorError.verificationFailed(
                    "The saved text did not match the applied content on reread."
                )
            }
            self.document = reread.document
            self.generation = reread.generation
            self.baselineText = reread.document.text
        })
    }
}

/// UTF-16 line starts for gutter numbering and find results.
struct TextLineIndex: Sendable {
    let text: String
    let lineStarts: [Int]

    init(text: String) {
        self.text = text
        var starts: [Int] = [0]
        for (offset, unit) in text.utf16.enumerated() where unit == 0x0A {
            starts.append(offset + 1)
        }
        self.lineStarts = starts
    }

    var lineCount: Int { lineStarts.count }

    func lineNumber(containingUTF16Offset offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }
}
