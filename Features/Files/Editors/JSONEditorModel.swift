import Foundation
import Observation

/// JSON model: source draft plus the validated tree derived from it.
///
/// Saving re-encodes the draft through `DocumentCodec.encodeText` so the original encoding
/// and line endings are preserved. Formatting and the tree never rewrite the source on
/// their own: they operate on a parse that keeps order, duplicates and number literals.
@MainActor
@Observable
public final class JSONEditorModel {
    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var document: DecodedTextDocument?
    public private(set) var generation: FileGenerationStamp?
    public private(set) var baselineText = ""
    public var draftText = ""
    public private(set) var readOnlyReason: String?

    public private(set) var parsed: JSONDocument?
    public private(set) var parseErrorText: String?
    public private(set) var treeRows: [JSONParser.TreeRow] = []
    public private(set) var isTreeTruncated = false

    public let controller = EditorDraftController()

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public var isReadOnly: Bool { readOnlyReason != nil }

    public var byteCount: Int { draftText.utf8.count }

    public var issues: [JSONParseIssue] { parsed?.issues ?? [] }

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
            readOnlyReason = TextEditorModel.readOnlyReason(for: loaded.document)
            reparse()
            controller.reset()
            controller.markBaseline()
        } catch {
            document = nil
            generation = nil
            readOnlyReason = nil
            loadFailure = editorErrorText(error)
        }
    }

    public func setDraft(_ text: String) {
        guard !isReadOnly, !controller.isApplying else { return }
        guard text != draftText else { return }
        draftText = text
        reparse()
        controller.markDraftChanged()
    }

    public func discard() async {
        guard controller.isDirty, !controller.isApplying else { return }
        draftText = baselineText
        reparse()
        controller.failureMessage = nil
        controller.successMessage = nil
        controller.markBaseline()
    }

    /// Formats the draft through the lossless serializer. Returns the real failure text, or
    /// nil when the source was already canonical or was reformatted.
    public func formatDraft() -> String? {
        guard !controller.isApplying else {
            return NSLocalizedString("editor.commit.in_progress", comment: "")
        }
        guard !isReadOnly else {
            return NSLocalizedString("editor.json.readonly_format", comment: "")
        }
        do {
            let document = try JSONParser.parse(text: draftText)
            guard document.isLosslessRewriteSafe else {
                return NSLocalizedString("editor.json.lossy_rewrite_refused", comment: "")
            }
            let formatted = JSONSerializer.serialize(document.root, pretty: true)
            guard formatted != draftText else { return nil }
            setDraft(formatted)
            return nil
        } catch {
            return editorErrorText(error)
        }
    }

    public func apply() async {
        guard controller.canApply, !isReadOnly, let metadata = document?.metadata, let generation else { return }
        let text = draftText
        let expectedGeneration = generation

        await controller.commit({
            // Refuse to commit a source the parser rejects: the tree and the file must agree.
            _ = try JSONParser.parse(text: text)
            let encoded = try services.documentCodec.encodeText(text, preserving: metadata)
            guard Int64(encoded.count) <= TextEditorModel.maxEditableBytes else {
                throw OsmiumError.fileTooLargeForTextEditing(
                    bytes: Int64(encoded.count),
                    limit: TextEditorModel.maxEditableBytes
                )
            }
            let result = try await PrivilegedDirectoryAccess.withAncestorLease(
                forFileAt: target.url,
                isInsideDocuments: target.isInsideDocuments
            ) {
                try await services.journalBridge.saveDocumentData(
                    encoded,
                    to: target.url,
                    expectedGeneration: expectedGeneration,
                    context: target.writeContext(note: "JSON source save")
                )
            }
            self.generation = result.generation
            baselineText = text
            return result.receipt
        }, reopen: { [weak self] in
            guard let self else { return }
            let reread = try services.documentCodec.loadText(at: target.url)
            guard reread.document.text == text else {
                throw EditorError.verificationFailed("The saved JSON did not match the applied content on reread.")
            }
            document = reread.document
            self.generation = reread.generation
            baselineText = reread.document.text
            reparse()
        })
    }

    private func reparse() {
        do {
            let document = try JSONParser.parse(text: draftText)
            parsed = document
            parseErrorText = nil
            let flattened = JSONParser.treeRows(for: document)
            treeRows = flattened.rows
            isTreeTruncated = flattened.isTruncated
        } catch {
            parsed = nil
            treeRows = []
            isTreeTruncated = false
            parseErrorText = editorErrorText(error)
        }
    }
}
