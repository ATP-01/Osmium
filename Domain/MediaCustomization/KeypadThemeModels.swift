// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Darwin
import Foundation

public struct KeypadThemeNode: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case directory
        case regularFile
        case symbolicLink
        case other
    }

    public struct Identity: Sendable, Equatable, Hashable {
        public let device: dev_t
        public let inode: ino_t
        public let type: mode_t

        public init(device: dev_t, inode: ino_t, type: mode_t) {
            self.device = device
            self.inode = inode
            self.type = type
        }

        public init(_ metadata: stat) {
            self.device = metadata.st_dev
            self.inode = metadata.st_ino
            self.type = metadata.st_mode & mode_t(S_IFMT)
        }
    }

    public let kind: Kind
    public let size: Int
    public let detail: String?
    public let identity: Identity?

    public init(kind: Kind, size: Int, detail: String? = nil, identity: Identity? = nil) {
        self.kind = kind
        self.size = size
        self.detail = detail
        self.identity = identity
    }

    public var diagnosticDescription: String { detail ?? kind.rawValue }
}

public protocol KeypadThemeIO: Sendable {
    var libraryRootPath: String { get }
    func prepareAccess() throws
    func node(at path: String) throws -> KeypadThemeNode?
    func children(of directory: String, limit: Int) throws -> [String]
    func read(_ path: String, limit: Int) throws -> Data
    func writeExisting(_ path: String, data: Data) throws
}

public struct PasscodeKeypadSnapshot: Sendable, Hashable {
    public let directories: [String]
    public let targetCount: Int
    public let setCount: Int
    public let hasBackup: Bool
    public let issues: [String]

    public var canApply: Bool { targetCount > 0 && setCount > 0 && issues.isEmpty }

    public init(
        directories: [String],
        targetCount: Int,
        setCount: Int,
        hasBackup: Bool,
        issues: [String]
    ) {
        self.directories = directories
        self.targetCount = targetCount
        self.setCount = setCount
        self.hasBackup = hasBackup
        self.issues = issues
    }
}

public struct PasscodeKeypadReport: Sendable, Hashable {
    public let fileCount: Int
    public let directories: [String]
    public let skippedPaths: [String]
    public let receipt: MediaTransactionReceipt

    public init(
        fileCount: Int,
        directories: [String],
        skippedPaths: [String] = [],
        receipt: MediaTransactionReceipt
    ) {
        self.fileCount = fileCount
        self.directories = directories
        self.skippedPaths = skippedPaths
        self.receipt = receipt
    }
}

public enum DialerAppearanceStyle: String, Sendable, Codable, Hashable {
    case light
    case dark

    public var token: String {
        switch self {
        case .light: return "mask"
        case .dark: return "white"
        }
    }
}

public enum DialerKeyID: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case one, two, three, four, five, six, seven, eight, nine, star, zero, pound

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .one: return "1"
        case .two: return "2"
        case .three: return "3"
        case .four: return "4"
        case .five: return "5"
        case .six: return "6"
        case .seven: return "7"
        case .eight: return "8"
        case .nine: return "9"
        case .star: return "*"
        case .zero: return "0"
        case .pound: return "#"
        }
    }

    public func fileNames(prefix: String) -> [String] {
        let suffixes = [
            "--mask.png",
            "--white.png",
            "-hi-mask.png",
            "-hi-white.png",
            "--white-bold.png",
            "--mask-bold.png"
        ]
        let key: String
        switch self {
        case .one: key = "-1-"
        case .two: key = "-2-A B C"
        case .three: key = "-3-D E F"
        case .four: key = "-4-G H I"
        case .five: key = "-5-J K L"
        case .six: key = "-6-M N O"
        case .seven: key = "-7-P Q R S"
        case .eight: key = "-8-T U V"
        case .nine: key = "-9-W X Y Z"
        case .star: key = "-*-"
        case .zero: key = "-0-+"
        case .pound: key = "-#-"
        }
        return suffixes.map { prefix + key + $0 }
    }

    public func accentedFileName(prefix: String, appearance: DialerAppearanceStyle) -> String {
        let names = fileNames(prefix: prefix)
        switch appearance {
        case .dark: return names[1]
        case .light: return names[0]
        }
    }
}

public enum DialerKeySize: Int, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case defaultSize, small, medium, large, custom

    public var id: Int { rawValue }

    public var dimension: CGFloat {
        switch self {
        case .small: return 150
        case .medium: return 205
        case .large: return 225
        case .defaultSize, .custom: return 0
        }
    }
}

public enum DialerKeySizeLimits {
    public static let min: CGFloat = 50
    public static let max: CGFloat = 2500
}

public struct DialerKeyItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: DialerKeyID { keyID }
    public let keyID: DialerKeyID
    public var imageData: Data
    public var originalImageData: Data

    public init(keyID: DialerKeyID, imageData: Data = Data(), originalImageData: Data = Data()) {
        self.keyID = keyID
        self.imageData = imageData
        self.originalImageData = originalImageData
    }
}

public struct DialerCommitReport: Sendable, Hashable {
    public let updatedKeys: [DialerKeyID]
    public let fileCount: Int
    public let prefix: String
    public let receipt: MediaTransactionReceipt

    public init(
        updatedKeys: [DialerKeyID],
        fileCount: Int,
        prefix: String,
        receipt: MediaTransactionReceipt
    ) {
        self.updatedKeys = updatedKeys
        self.fileCount = fileCount
        self.prefix = prefix
        self.receipt = receipt
    }
}
