import Foundation
import Observation

/// read-only Mach-O page model. Parsing is done by `BinaryInspector`; a slice that
/// cannot be parsed is reported through its own warning while the other slices survive.
@MainActor
@Observable
public final class MachOViewerModel {
    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var report: MachOInspectionReport?

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public func load() async {
        isLoading = true
        loadFailure = nil
        defer { isLoading = false }
        do {
            report = try services.binaryInspector.inspectMachO(at: target.url)
        } catch {
            report = nil
            loadFailure = editorErrorText(error)
        }
    }
}

/// metadata/inspector page model.
@MainActor
@Observable
public final class FileMetadataModel {
    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var report: FileMetadataReport?

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public func load() async {
        isLoading = true
        loadFailure = nil
        defer { isLoading = false }
        do {
            report = try services.binaryInspector.inspectFileMetadata(at: target.url, computeSHA256: true)
        } catch {
            report = nil
            loadFailure = editorErrorText(error)
        }
    }
}

/// Runs one installed JavaScript inspector against the real file bytes. A missing
/// inspector folder, an invalid manifest or a script failure is reported as-is.
@MainActor
@Observable
public final class CustomInspectorModel {
    public let target: EditorFileTarget

    public private(set) var descriptors: [CustomInspectorDescriptor] = []
    public private(set) var discoveryProblems: [String] = []
    public private(set) var selected: CustomInspectorDescriptor?
    public private(set) var isRunning = false
    public private(set) var result: InspectorExecutionResult?
    public private(set) var failureMessage: String?

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public func discover() {
        let report = services.discoverInspectors()
        descriptors = report.inspectors.filter { $0.matches(fileName: target.fileName) }
        discoveryProblems = report.problems
        if selected == nil { selected = descriptors.first }
    }

    public func select(_ descriptor: CustomInspectorDescriptor) {
        selected = descriptor
        result = nil
        failureMessage = nil
    }

    public func run() async {
        guard let selected else {
            failureMessage = NSLocalizedString("editor.inspector.none_selected", comment: "")
            return
        }
        isRunning = true
        failureMessage = nil
        result = nil
        defer { isRunning = false }

        do {
            let loaded = try POSIXFileIO.readRegularFileWithGeneration(
                at: target.url,
                maxBytes: CustomInspectorRuntime.maxInputBytes
            )
            result = try services.binaryInspector.runInspector(
                selected,
                bytes: loaded.data,
                truncated: false,
                fileName: target.fileName,
                fileSize: loaded.generation.size,
                timeLimit: 2.0
            )
        } catch {
            failureMessage = editorErrorText(error)
        }
    }
}
