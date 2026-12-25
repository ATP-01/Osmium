// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (DeviceConsole.swift, DeviceConnectionModel.swift,
// DevicePairingStore.swift, NotificationSoundLogParser.swift, NotificationSoundCaptureModel.swift).

import Foundation

public enum DeviceConsoleError: Error, Sendable, Equatable, LocalizedError {
    case unavailable
    case busy
    case invalidGeneration
    case cancelled
    case staleCallbackRejected
    case pairingFileInvalid(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return NSLocalizedString("diagnostics.console.backend_unavailable", comment: "")
        case .busy:
            return "Another pairing or syslog capture session is already active."
        case .invalidGeneration:
            return "Session generation is no longer active."
        case .cancelled:
            return "Device console session was cancelled."
        case .staleCallbackRejected:
            return "Rejected callback from a stopped or superseded session generation."
        case .pairingFileInvalid(let reason):
            return reason
        case .failed(let message):
            return message
        }
    }
}

public struct DevicePairingOutcome: Codable, Sendable, Equatable {
    public var deviceName: String
    public var deviceModel: String
    public var deviceUDID: String
    public var pairingFilePath: String
    public var hostAltIRKHex: String

    public init(
        deviceName: String,
        deviceModel: String,
        deviceUDID: String,
        pairingFilePath: String,
        hostAltIRKHex: String
    ) {
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.deviceUDID = deviceUDID
        self.pairingFilePath = pairingFilePath
        self.hostAltIRKHex = hostAltIRKHex
    }
}

public struct DevicePairingRecord: Codable, Sendable, Equatable {
    public var deviceName: String
    public var deviceModel: String
    public var deviceUDID: String
    public var pairingFilePath: String
    public var hostAltIRKHex: String
    public var pairedAt: Date
    public var lastConnected: Date?

    public init(
        deviceName: String,
        deviceModel: String,
        deviceUDID: String,
        pairingFilePath: String,
        hostAltIRKHex: String,
        pairedAt: Date,
        lastConnected: Date? = nil
    ) {
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.deviceUDID = deviceUDID
        self.pairingFilePath = pairingFilePath
        self.hostAltIRKHex = hostAltIRKHex
        self.pairedAt = pairedAt
        self.lastConnected = lastConnected
    }
}

public enum DevicePairingState: Sendable, Equatable {
    case idle
    case advertising(serviceID: String?, port: UInt16?)
    case pairing(pin: String)
    case paired(DevicePairingRecord?)
    case failed(String)
}

public enum LoopbackVPNState: Sendable, Equatable {
    case unknown
    case checking
    case ready(String)
    case unavailable
}

public struct CapturedNotificationSound: Codable, Hashable, Sendable, Identifiable {
    public enum Origin: String, Codable, Sendable {
        case appData
        case appGroup
        case bundle
        case system
        case unknown
    }

    public var bundleID: String
    public var filename: String
    public var origin: Origin
    public var relativeLocation: String?
    public var lastSeen: Date
    public var needsReconfirm: Bool?

    public init(
        bundleID: String,
        filename: String,
        origin: Origin,
        relativeLocation: String? = nil,
        lastSeen: Date = Date(),
        needsReconfirm: Bool? = nil
    ) {
        self.bundleID = bundleID
        self.filename = filename
        self.origin = origin
        self.relativeLocation = relativeLocation
        self.lastSeen = lastSeen
        self.needsReconfirm = needsReconfirm
    }

    public static func cleanedName(_ name: String) -> String {
        var value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: ";,，。；、\"'“”‘’)]}>")
        while let last = value.last, last.unicodeScalars.allSatisfy({ trailing.contains($0) }) {
            value.removeLast()
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    public static func normalizedName(_ name: String) -> String {
        let lower = cleanedName(name)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        let extensions = ["aiff", "flac", "m4a", "caf", "wav", "mp3", "aac", "aif"]
        for ext in extensions where lower.hasSuffix(ext) {
            let base = String(lower.dropLast(ext.count))
            if !base.isEmpty, !base.hasSuffix(".") {
                return base + "." + ext
            }
            break
        }
        return lower
    }

    public var identityFilename: String { Self.normalizedName(filename) }
    public var cleanFilename: String { Self.cleanedName(filename) }
    public var id: String { bundleID + "\u{0}" + identityFilename }
    public var representsReplaceableFile: Bool { origin != .system && !filename.isEmpty }
}

public enum CapturedSoundEvent: Sendable, Equatable {
    case snapshot([CapturedNotificationSound])
    case upsert(CapturedNotificationSound)
    case remove(String)
    case sessionStateChanged(CaptureSessionState)
}

public struct CapturedSoundStoreLimits: Sendable, Equatable {
    public var maxCount: Int
    public var maxFilenameLength: Int
    public var maxBundleLength: Int
    public var maxLocationLength: Int
    public var maxFileSize: Int

    public init(
        maxCount: Int = 2048,
        maxFilenameLength: Int = 255,
        maxBundleLength: Int = 255,
        maxLocationLength: Int = 255,
        maxFileSize: Int = 2 * 1024 * 1024
    ) {
        self.maxCount = maxCount
        self.maxFilenameLength = maxFilenameLength
        self.maxBundleLength = maxBundleLength
        self.maxLocationLength = maxLocationLength
        self.maxFileSize = maxFileSize
    }
}

public enum CaptureState: Sendable, Equatable {
    case idle
    case connecting
    case capturing
    case stopped
    case failed(String)

    public var isRunning: Bool {
        self == .connecting || self == .capturing
    }
}

/// Low-level transport backend for `DeviceConsole` (implemented natively via
/// `GXDeviceConsole.h` / `gx_device_console` Rust staticlib, or injected in tests).
public protocol DeviceConsoleBackend: Sendable {
    var isAvailable: Bool { get }
    func setTargetHosts(_ hosts: [String])
    func clearTargetHosts()
    func beginSession() -> UInt64
    func cancelSession(generation: UInt64)
    func runPairing(
        generation: UInt64,
        bindAddr: String,
        port: UInt16,
        name: String,
        model: String,
        outPath: String,
        altIRKHex: String,
        ready: @escaping @Sendable (_ serviceID: String, _ port: UInt16, _ txt: [String: String]) -> Void,
        pin: @escaping @Sendable (_ pin: String) -> Void
    ) async throws -> DevicePairingOutcome
    func runSyslog(
        generation: UInt64,
        pairingPath: String,
        line: @escaping @Sendable (_ line: String) -> Void
    ) async throws
}

public protocol PairableHostAdvertising: Sendable {
    func publish(port: UInt16, serviceID: String, txt: [String: String])
    func stop()
}

public protocol CaptureKeepAlive: Sendable {
    func start()
    func stop()
}
