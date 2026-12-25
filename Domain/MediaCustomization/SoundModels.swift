// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct AudioStreamInfo: Sendable, Hashable, Codable {
    public let duration: Double
    public let sampleRate: Double
    public let channels: UInt32
    public let formatID: UInt32
    public let frameLength: Int64
    public let peakAmplitude: Float
    public let byteCount: Int

    public init(
        duration: Double,
        sampleRate: Double,
        channels: UInt32,
        formatID: UInt32,
        frameLength: Int64,
        peakAmplitude: Float,
        byteCount: Int
    ) {
        self.duration = duration
        self.sampleRate = sampleRate
        self.channels = channels
        self.formatID = formatID
        self.frameLength = frameLength
        self.peakAmplitude = peakAmplitude
        self.byteCount = byteCount
    }
}

public struct AppSoundEntry: Identifiable, Hashable, Codable, Sendable {
    public let path: String
    public let bytes: Int64
    public let device: UInt64
    public let inode: UInt64
    public var group: String?

    public var id: String {
        (group.map { $0 + ":" } ?? "") + path
    }

    public init(
        path: String,
        bytes: Int64,
        device: UInt64,
        inode: UInt64,
        group: String? = nil
    ) {
        self.path = path
        self.bytes = bytes
        self.device = device
        self.inode = inode
        self.group = group
    }
}

public struct AppSoundFileSnapshot: Sendable, Hashable {
    public let data: Data
    public let device: UInt64
    public let inode: UInt64
    public let mode: UInt16
    public let protection: Int32?

    public init(
        data: Data,
        device: UInt64,
        inode: UInt64,
        mode: UInt16,
        protection: Int32?
    ) {
        self.data = data
        self.device = device
        self.inode = inode
        self.mode = mode
        self.protection = protection
    }
}

public struct AppSoundScanResult: Sendable, Hashable {
    public let files: [AppSoundEntry]
    public let partial: Bool

    public init(files: [AppSoundEntry], partial: Bool) {
        self.files = files
        self.partial = partial
    }
}

public struct AppSoundSelection: Sendable, Hashable {
    public let entry: AppSoundEntry
    public let current: AppSoundFileSnapshot
    public let streamInfo: AudioStreamInfo
    public let canRestore: Bool
    public let isAddedOverride: Bool

    public var duration: Double { streamInfo.duration }

    public init(
        entry: AppSoundEntry,
        current: AppSoundFileSnapshot,
        streamInfo: AudioStreamInfo,
        canRestore: Bool,
        isAddedOverride: Bool
    ) {
        self.entry = entry
        self.current = current
        self.streamInfo = streamInfo
        self.canRestore = canRestore
        self.isAddedOverride = isAddedOverride
    }
}

public struct CallToneSpec: Sendable, Hashable, Codable {
    public let name: String
    public let optional: Bool

    public var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    public init(name: String, optional: Bool) {
        self.name = name
        self.optional = optional
    }

    public static let canonicalRelativeDirectory = "Library/CallServices/Greetings/default"

    public static let defaultSpecs: [CallToneSpec] = [
        CallToneSpec(name: "StartDisclosureWithTone.m4a", optional: false),
        CallToneSpec(name: "StartDisclosure.caf", optional: true),
        CallToneSpec(name: "StopDisclosure.caf", optional: false)
    ]
}

public enum CallToneState: String, Sendable, Hashable, Codable {
    case original
    case silenced
    case partial
}

public struct CallToneFileStatus: Sendable, Hashable, Codable {
    public let name: String
    public let present: Bool
    public let silent: Bool
    public let locked: Bool
    public let hasBackup: Bool
    public let byteCount: Int
    public let peakAmplitude: Float?
    public let sha256: String?

    public init(
        name: String,
        present: Bool,
        silent: Bool,
        locked: Bool,
        hasBackup: Bool,
        byteCount: Int,
        peakAmplitude: Float?,
        sha256: String?
    ) {
        self.name = name
        self.present = present
        self.silent = silent
        self.locked = locked
        self.hasBackup = hasBackup
        self.byteCount = byteCount
        self.peakAmplitude = peakAmplitude
        self.sha256 = sha256
    }
}

public struct CallToneInspection: Sendable, Hashable, Codable {
    public let state: CallToneState
    public let isLocked: Bool
    public let hasBackup: Bool
    public let backupDate: Date?
    public let files: [CallToneFileStatus]

    public init(
        state: CallToneState,
        isLocked: Bool,
        hasBackup: Bool,
        backupDate: Date?,
        files: [CallToneFileStatus]
    ) {
        self.state = state
        self.isLocked = isLocked
        self.hasBackup = hasBackup
        self.backupDate = backupDate
        self.files = files
    }
}
