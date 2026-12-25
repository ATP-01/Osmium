// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum CaptureSessionState: Sendable, Equatable, Codable {
    case idle
    case connecting
    case capturing
    case stopped
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .connecting, .capturing:
            return true
        case .idle, .stopped, .failed:
            return false
        }
    }
}

public struct CaptureStoreLimits: Sendable, Hashable {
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

public struct NotificationLogParserOptions: Sendable, Hashable {
    public var requestTTL: TimeInterval
    public var capacity: Int
    public var maxLineLength: Int
    public var continuationWindow: TimeInterval

    public init(
        requestTTL: TimeInterval = 300,
        capacity: Int = 512,
        maxLineLength: Int = 65_536,
        continuationWindow: TimeInterval = 5
    ) {
        self.requestTTL = requestTTL
        self.capacity = capacity
        self.maxLineLength = maxLineLength
        self.continuationWindow = continuationWindow
    }
}

public struct CaptureImportResult: Sendable, Hashable {
    public let parsedCount: Int
    public let changedCount: Int
    public let changedSounds: [CapturedNotificationSound]

    public init(
        parsedCount: Int,
        changedCount: Int,
        changedSounds: [CapturedNotificationSound]
    ) {
        self.parsedCount = parsedCount
        self.changedCount = changedCount
        self.changedSounds = changedSounds
    }
}
