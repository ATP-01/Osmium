import Foundation
import Observation

/// Owns routing, target resolution and the per-mode models for one viewer session.
///
/// Resolution failures are surfaced verbatim: a path the sandbox cannot reach is never
/// substituted with a Documents copy.
@MainActor
@Observable
public final class FileViewerModel {
    public let location: EditorFileLocation
    public let services: EditorEngineServices
    public let handle = EditorPageHandle()
    /// Stable per cached model: view recreation must reuse the
    /// same veto token or the old one leaks in the router set.
    public let vetoToken = UUID()

    public private(set) var isLoading = false
    public private(set) var resolveFailure: String?
    public private(set) var detectFailure: String?
    public private(set) var target: EditorFileTarget?
    public private(set) var suggestion: FileModeSuggestion?
    public private(set) var metadata: FileMetadataReport?

    public private(set) var requestedMode: EditorOpenMode
    public private(set) var activeMode: EditorOpenMode = .auto

    private let resolver: EditorFileResolver

    // Lazily built mode models so switching modes keeps each draft intact.
    private var textModel: TextEditorModel?
    private var jsonModel: JSONEditorModel?
    private var plistModel: PlistEditorModel?
    private var hexModel: HexEditorModel?
    private var sqliteModel: SQLiteEditorModel?
    private var machOModel: MachOViewerModel?
    private var metadataModel: FileMetadataModel?
    private var inspectorModel: CustomInspectorModel?

    public init(
        location: EditorFileLocation,
        requestedMode: EditorOpenMode,
        services: EditorEngineServices,
        resolver: EditorFileResolver
    ) {
        self.location = location
        self.requestedMode = requestedMode
        self.services = services
        self.resolver = resolver
    }

    public var fileName: String { location.fileName }

    public var displayPath: String { location.displayPath }

    public var isLocked: Bool {
        guard let flags = metadata?.flags else { return false }
        return flags.contains("uchg") || flags.contains("schg")
    }

    public var sizeText: String {
        guard let size = metadata?.fileSize ?? suggestion?.fileSize else { return "" }
        return ByteFormatter.format(Int64(bitPattern: size))
    }

    public var isTruncatedPreview: Bool { suggestion?.isHeadOnly ?? false }

    public var detectionSummary: String {
        guard let suggestion else { return "" }
        return NSLocalizedString(suggestion.reason.messageKey, comment: "")
    }

    public var canSwitchMode: Bool { target != nil }

    // MARK: - Load

    public func load() async {
        guard target == nil, resolveFailure == nil else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let resolved = try resolver.resolve(location)
            target = resolved
        } catch {
            // The real access error is shown; no fallback directory is substituted.
            resolveFailure = editorErrorText(error)
            return
        }

        guard let target else { return }
        do {
            let detected = try services.fileModeRouter.detect(at: target.url)
            suggestion = detected
        } catch {
            suggestion = nil
            detectFailure = editorErrorText(error)
        }

        do {
            metadata = try services.binaryInspector.inspectFileMetadata(at: target.url, computeSHA256: false)
        } catch {
            metadata = nil
        }

        activeMode = requestedMode == .auto ? (suggestion?.mode ?? .hex) : requestedMode
    }

    public func requestMode(_ mode: EditorOpenMode) {
        guard target != nil else { return }
        requestedMode = mode
        activeMode = mode == .auto ? (suggestion?.mode ?? .hex) : mode
        handle.unregisterAll()
    }

    // MARK: - Mode models

    public func textModelIfLoaded() -> TextEditorModel? { textModel }

    public func makeTextModel() -> TextEditorModel {
        if let textModel { return textModel }
        let created = TextEditorModel(target: requireTarget(), services: services)
        textModel = created
        return created
    }

    public func makeJSONModel() -> JSONEditorModel {
        if let jsonModel { return jsonModel }
        let created = JSONEditorModel(target: requireTarget(), services: services)
        jsonModel = created
        return created
    }

    public func makePlistModel() -> PlistEditorModel {
        if let plistModel { return plistModel }
        let created = PlistEditorModel(target: requireTarget(), services: services)
        plistModel = created
        return created
    }

    public func makeHexModel() -> HexEditorModel {
        if let hexModel { return hexModel }
        let created = HexEditorModel(target: requireTarget(), services: services)
        hexModel = created
        return created
    }

    public func makeSQLiteModel() -> SQLiteEditorModel {
        if let sqliteModel { return sqliteModel }
        let created = SQLiteEditorModel(target: requireTarget(), services: services)
        sqliteModel = created
        return created
    }

    public func makeMachOModel() -> MachOViewerModel {
        if let machOModel { return machOModel }
        let created = MachOViewerModel(target: requireTarget(), services: services)
        machOModel = created
        return created
    }

    public func makeMetadataModel() -> FileMetadataModel {
        if let metadataModel { return metadataModel }
        let created = FileMetadataModel(target: requireTarget(), services: services)
        metadataModel = created
        return created
    }

    public func makeInspectorModel() -> CustomInspectorModel {
        if let inspectorModel { return inspectorModel }
        let created = CustomInspectorModel(target: requireTarget(), services: services)
        inspectorModel = created
        return created
    }

    private func requireTarget() -> EditorFileTarget {
        guard let target else {
            // A mode page is only built after `load()` resolved a real target, so this is a
            // programming error rather than a runtime state the UI can be in.
            preconditionFailure("Viewer target must be resolved before building a mode model")
        }
        return target
    }

    // MARK: - Teardown

    public func close() async {
        handle.unregisterAll()
        await hexModel?.close()
        hexModel = nil
        sqliteModel?.cleanExport()
        await sqliteModel?.close()
        sqliteModel = nil
        textModel = nil
        jsonModel = nil
        plistModel = nil
        machOModel = nil
        metadataModel = nil
        inspectorModel = nil
    }
}
