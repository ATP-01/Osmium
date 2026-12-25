//
//  BinaryInspectorModels.swift
//  Osmium
//
//  Domain models for Mach-O binary parsing, custom JavaScript inspectors,
//  and low-level file metadata inspection.
//

import Foundation

public struct MachOLibrary: Sendable, Equatable, Hashable {
    public let path: String
    public let version: String
    public let kind: String?

    public init(path: String, version: String, kind: String? = nil) {
        self.path = path
        self.version = version
        self.kind = kind
    }
}

public struct MachOSegment: Sendable, Equatable, Hashable {
    public let name: String
    public let vmSize: UInt64

    public init(name: String, vmSize: UInt64) {
        self.name = name
        self.vmSize = vmSize
    }
}

public struct MachOSignature: Sendable, Equatable, Hashable {
    public var identifier: String?
    public var teamID: String?
    public var adhoc: Bool
    public var hasCMS: Bool
    public var entitlements: String?

    public init(
        identifier: String? = nil,
        teamID: String? = nil,
        adhoc: Bool = false,
        hasCMS: Bool = false,
        entitlements: String? = nil
    ) {
        self.identifier = identifier
        self.teamID = teamID
        self.adhoc = adhoc
        self.hasCMS = hasCMS
        self.entitlements = entitlements
    }
}

public struct MachOSlice: Identifiable, Sendable, Equatable, Hashable {
    public let id: UUID
    public var cpu: String
    public var fileType: String
    public var flags: [String]
    public var uuid: String?
    public var platform: String?
    public var minOS: String?
    public var sdk: String?
    public var encrypted: Bool?
    public var installName: String?
    public var libraries: [MachOLibrary]
    public var rpaths: [String]
    public var segments: [MachOSegment]
    public var signature: MachOSignature?
    public var warnings: [String]

    public init(
        id: UUID = UUID(),
        cpu: String = "",
        fileType: String = "",
        flags: [String] = [],
        uuid: String? = nil,
        platform: String? = nil,
        minOS: String? = nil,
        sdk: String? = nil,
        encrypted: Bool? = nil,
        installName: String? = nil,
        libraries: [MachOLibrary] = [],
        rpaths: [String] = [],
        segments: [MachOSegment] = [],
        signature: MachOSignature? = nil,
        warnings: [String] = []
    ) {
        self.id = id
        self.cpu = cpu
        self.fileType = fileType
        self.flags = flags
        self.uuid = uuid
        self.platform = platform
        self.minOS = minOS
        self.sdk = sdk
        self.encrypted = encrypted
        self.installName = installName
        self.libraries = libraries
        self.rpaths = rpaths
        self.segments = segments
        self.signature = signature
        self.warnings = warnings
    }
}

public struct MachOInspectionReport: Sendable, Equatable {
    public let isFat: Bool
    public let slices: [MachOSlice]
    public let warnings: [String]

    public init(isFat: Bool, slices: [MachOSlice], warnings: [String] = []) {
        self.isFat = isFat
        self.slices = slices
        self.warnings = warnings
    }
}

public struct CustomInspectorDescriptor: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { folderURL.standardizedFileURL.path }
    public let name: String
    public let folderURL: URL
    public let scriptURL: URL
    public let dataURL: URL?
    public let inspectorDescription: String?
    public let extensions: [String]

    public init(
        name: String,
        folderURL: URL,
        scriptURL: URL,
        dataURL: URL?,
        inspectorDescription: String?,
        extensions: [String]
    ) {
        self.name = name
        self.folderURL = folderURL
        self.scriptURL = scriptURL
        self.dataURL = dataURL
        self.inspectorDescription = inspectorDescription
        self.extensions = extensions
    }

    public func matches(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        for candidate in extensions {
            if candidate == "*" || (!ext.isEmpty && candidate == ext) {
                return true
            }
        }
        return false
    }
}

public struct InspectorRow: Sendable, Equatable, Hashable {
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct InspectorSection: Sendable, Equatable, Hashable {
    public let title: String?
    public let rows: [InspectorRow]
    public let text: String?

    public init(title: String? = nil, rows: [InspectorRow] = [], text: String? = nil) {
        self.title = title
        self.rows = rows
        self.text = text
    }
}

public struct InspectorExecutionResult: Sendable, Equatable {
    public let title: String?
    public let sections: [InspectorSection]
    public let log: [String]
    public let capped: Bool
    public let inputCut: Bool

    public init(
        title: String?,
        sections: [InspectorSection],
        log: [String],
        capped: Bool,
        inputCut: Bool
    ) {
        self.title = title
        self.sections = sections
        self.log = log
        self.capped = capped
        self.inputCut = inputCut
    }

    public var plainText: String {
        var out = ""
        if let title, !title.isEmpty {
            out += "\(title)\n\n"
        }
        for section in sections {
            if let sTitle = section.title, !sTitle.isEmpty {
                out += "\(sTitle)\n"
            }
            for row in section.rows {
                out += "\(row.label): \(row.value)\n"
            }
            if let text = section.text, !text.isEmpty {
                out += "\(text)\n"
            }
            out += "\n"
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct InspectorDiscoveryReport: Sendable, Equatable {
    public let inspectors: [CustomInspectorDescriptor]
    public let problems: [String]

    public init(inspectors: [CustomInspectorDescriptor], problems: [String]) {
        self.inspectors = inspectors
        self.problems = problems
    }
}

public enum DetectedFileKind: String, Codable, Sendable, Hashable {
    case machO
    case sqlite
    case binaryPlist
    case xmlPlist
    case media
    case text
    case binary
}

public struct FileMetadataReport: Sendable, Equatable {
    public let url: URL
    public let fileSize: UInt64
    public let allocatedBytes: UInt64
    public let permissionsOctal: String
    public let uid: UInt32
    public let gid: UInt32
    public let flags: [String]
    public let createdAt: Date?
    public let modifiedAt: Date?
    public let generation: FileGenerationStamp?
    public let sha256: String?
    public let detectedKind: DetectedFileKind

    public init(
        url: URL,
        fileSize: UInt64,
        allocatedBytes: UInt64,
        permissionsOctal: String,
        uid: UInt32,
        gid: UInt32,
        flags: [String],
        createdAt: Date?,
        modifiedAt: Date?,
        generation: FileGenerationStamp?,
        sha256: String?,
        detectedKind: DetectedFileKind
    ) {
        self.url = url
        self.fileSize = fileSize
        self.allocatedBytes = allocatedBytes
        self.permissionsOctal = permissionsOctal
        self.uid = uid
        self.gid = gid
        self.flags = flags
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.generation = generation
        self.sha256 = sha256
        self.detectedKind = detectedKind
    }
}

public protocol BinaryInspectorProtocol: Sendable {
    func isMachO(_ header: Data) -> Bool
    func parseMachO(_ data: Data) throws -> MachOInspectionReport
    func inspectMachO(at url: URL) throws -> MachOInspectionReport
    func loadInspector(at folderURL: URL) throws -> CustomInspectorDescriptor
    func discoverInspectors(in rootURL: URL) -> InspectorDiscoveryReport
    func runInspector(
        _ descriptor: CustomInspectorDescriptor,
        bytes: Data,
        truncated: Bool,
        fileName: String,
        fileSize: UInt64,
        timeLimit: TimeInterval
    ) throws -> InspectorExecutionResult
    func inspectFileMetadata(at url: URL, computeSHA256: Bool) throws -> FileMetadataReport
}
