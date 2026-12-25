import Foundation

/// Shared engine stack for the viewers. Every member is the real implementation;
/// nothing here fakes a backend.
public struct EditorEngineServices: Sendable {
    public let documentCodec: DocumentCodec
    public let bytePatch: BytePatch
    public let binaryInspector: BinaryInspector
    public let mediaReader: MediaReader
    public let fileModeRouter: FileModeRouter
    public let journalBridge: OsmiumEditorJournalBridge
    public let inspectorRootURL: URL

    public init(
        documentCodec: DocumentCodec = DocumentCodec(),
        bytePatch: BytePatch = BytePatch(),
        binaryInspector: BinaryInspector = BinaryInspector(),
        mediaReader: MediaReader = MediaReader(),
        fileModeRouter: FileModeRouter = FileModeRouter(),
        journalBridge: OsmiumEditorJournalBridge,
        inspectorRootURL: URL
    ) {
        self.documentCodec = documentCodec
        self.bytePatch = bytePatch
        self.binaryInspector = binaryInspector
        self.mediaReader = mediaReader
        self.fileModeRouter = fileModeRouter
        self.journalBridge = journalBridge
        self.inspectorRootURL = inspectorRootURL
    }

    /// Scans the optional JavaScript inspector folder. When the folder is missing the page
    /// reports that no inspectors are installed instead of inventing one.
    public func discoverInspectors() -> InspectorDiscoveryReport {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inspectorRootURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return InspectorDiscoveryReport(inspectors: [], problems: [])
        }
        return binaryInspector.discoverInspectors(in: inspectorRootURL)
    }
}
