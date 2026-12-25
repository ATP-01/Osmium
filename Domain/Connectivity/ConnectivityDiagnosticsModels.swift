// SPDX-License-Identifier: GPL-3.0-only
// Diagnostics, probe, console and session-log models for the connectivity surface.

import Foundation

// MARK: - Quick checks

public enum ConnectivityCheckState: String, Sendable, Equatable, Hashable, CaseIterable {
    case pending
    case running
    case passed
    case failed
    case unavailable
    case cancelled

    public var isTerminal: Bool {
        self != .pending && self != .running
    }
}

public enum ConnectivityCleanupState: Sendable, Equatable, Hashable {
    case notRequired
    case pending
    case completed(String?)
    case failed(String)
}

public enum ConnectivityCheckID: String, Sendable, CaseIterable, Identifiable, Equatable, Hashable, Codable {
    case signature
    case xpc
    case targetAccess
    case backupReadability
    case space

    public var id: String { rawValue }

    public var titleKey: String { "diagnostics.check.\(rawValue)" }

    public var adviceKey: String { "diagnostics.advice.\(rawValue)" }
}

public struct ConnectivityCheckItem: Sendable, Equatable, Hashable, Identifiable {
    public let id: ConnectivityCheckID
    public var state: ConnectivityCheckState
    public var phaseKey: String?
    public var phaseDetail: String?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var errorCode: String?
    public var message: String?
    public var adviceKey: String?
    public var evidence: [String]
    public var target: String?
    public var cleanup: ConnectivityCleanupState

    public init(
        id: ConnectivityCheckID,
        state: ConnectivityCheckState = .pending,
        phaseKey: String? = nil,
        phaseDetail: String? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        errorCode: String? = nil,
        message: String? = nil,
        adviceKey: String? = nil,
        evidence: [String] = [],
        target: String? = nil,
        cleanup: ConnectivityCleanupState = .notRequired
    ) {
        self.id = id
        self.state = state
        self.phaseKey = phaseKey
        self.phaseDetail = phaseDetail
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errorCode = errorCode
        self.message = message
        self.adviceKey = adviceKey
        self.evidence = evidence
        self.target = target
        self.cleanup = cleanup
    }

    public var duration: TimeInterval? {
        guard let startedAt else { return nil }
        let end = finishedAt ?? Date()
        return max(0, end.timeIntervalSince(startedAt))
    }
}

/// Raw result of one quick check. The engine owns timing, phases and state; a probe only
/// reports what it actually observed, so an unavailable backend can never be reported as passed.
public struct ConnectivityCheckEvidence: Sendable, Equatable, Hashable {
    public enum Outcome: String, Sendable, Equatable, Hashable {
        case passed
        case failed
        case unavailable
    }

    public let outcome: Outcome
    public let phaseKey: String
    public let phaseDetail: String?
    public let errorCode: String?
    public let message: String?
    public let evidence: [String]
    public let target: String?
    public let cleanup: ConnectivityCleanupState

    public init(
        outcome: Outcome,
        phaseKey: String = "diagnostics.phase.observed",
        phaseDetail: String? = nil,
        errorCode: String? = nil,
        message: String? = nil,
        evidence: [String] = [],
        target: String? = nil,
        cleanup: ConnectivityCleanupState = .notRequired
    ) {
        self.outcome = outcome
        self.phaseKey = phaseKey
        self.phaseDetail = phaseDetail
        self.errorCode = errorCode
        self.message = message
        self.evidence = evidence
        self.target = target
        self.cleanup = cleanup
    }

    public static func unavailable(
        _ message: String,
        errorCode: String? = nil,
        target: String? = nil,
        evidence: [String] = []
    ) -> ConnectivityCheckEvidence {
        ConnectivityCheckEvidence(
            outcome: .unavailable,
            phaseKey: "diagnostics.phase.unavailable",
            errorCode: errorCode,
            message: message,
            evidence: evidence,
            target: target,
            cleanup: .notRequired
        )
    }
}

// MARK: - Advanced probe matrix

public enum ConnectivityProbeCategory: String, Sendable, CaseIterable, Identifiable, Equatable, Hashable, Codable {
    case control
    case tcp
    case unix
    case mach

    public var id: String { rawValue }

    public var titleKey: String { "diagnostics.probe.category.\(rawValue)" }
}

public struct ConnectivityProbeDescriptor: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let category: ConnectivityProbeCategory
    public let titleKey: String
    public let target: String
    public let timeoutSeconds: TimeInterval
    public let noteKey: String?

    public init(
        id: String,
        category: ConnectivityProbeCategory,
        titleKey: String,
        target: String,
        timeoutSeconds: TimeInterval,
        noteKey: String? = nil
    ) {
        self.id = id
        self.category = category
        self.titleKey = titleKey
        self.target = target
        self.timeoutSeconds = timeoutSeconds
        self.noteKey = noteKey
    }
}

public enum ConnectivityProbeState: String, Sendable, Equatable, Hashable, CaseIterable {
    case pending
    case running
    case reached
    case unreachable
    case unavailable
    case noResult
    case cancelled

    public var isTerminal: Bool {
        self != .pending && self != .running
    }
}

public struct ConnectivityProbeOutcome: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public var state: ConnectivityProbeState
    public var startedAt: Date?
    public var finishedAt: Date?
    public var detail: String?
    public var errorCode: String?
    public var cleanup: ConnectivityCleanupState

    public init(
        id: String,
        state: ConnectivityProbeState = .pending,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        detail: String? = nil,
        errorCode: String? = nil,
        cleanup: ConnectivityCleanupState = .notRequired
    ) {
        self.id = id
        self.state = state
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.detail = detail
        self.errorCode = errorCode
        self.cleanup = cleanup
    }

    public var elapsed: TimeInterval? {
        guard let startedAt else { return nil }
        let end = finishedAt ?? Date()
        return max(0, end.timeIntervalSince(startedAt))
    }
}

/// Raw result of one matrix probe. `noResult` is reserved for weak symbols without an
/// implementation; `unavailable` means the probe could not be attempted at all.
public struct ConnectivityProbeRawResult: Sendable, Equatable, Hashable {
    public let state: ConnectivityProbeState
    public let detail: String?
    public let errorCode: String?
    public let cleanup: ConnectivityCleanupState

    public init(
        state: ConnectivityProbeState,
        detail: String? = nil,
        errorCode: String? = nil,
        cleanup: ConnectivityCleanupState = .notRequired
    ) {
        self.state = state
        self.detail = detail
        self.errorCode = errorCode
        self.cleanup = cleanup
    }

    public static func noResult(_ detail: String) -> ConnectivityProbeRawResult {
        ConnectivityProbeRawResult(state: .noResult, detail: detail)
    }

    public static func unavailable(_ detail: String) -> ConnectivityProbeRawResult {
        ConnectivityProbeRawResult(state: .unavailable, detail: detail)
    }
}

// MARK: - Probe configuration (local diagnostics preferences, never a device write)

public struct ConnectivityProbeConfiguration: Codable, Sendable, Equatable, Hashable {
    public var loopbackHost: String
    public var customTCPHost: String
    public var customTCPPort: Int
    public var gatewayHost: String
    /// Local SOCKS5 proxy port; `0` means "not configured" and the probe stays unavailable.
    public var localSocksPort: Int
    /// Local HTTP proxy port; `0` means "not configured" and the probe stays unavailable.
    public var localHTTPProxyPort: Int

    public init(
        loopbackHost: String = "",
        customTCPHost: String = "",
        customTCPPort: Int = 0,
        gatewayHost: String = "",
        localSocksPort: Int = 0,
        localHTTPProxyPort: Int = 0
    ) {
        self.loopbackHost = loopbackHost
        self.customTCPHost = customTCPHost
        self.customTCPPort = customTCPPort
        self.gatewayHost = gatewayHost
        self.localSocksPort = localSocksPort
        self.localHTTPProxyPort = localHTTPProxyPort
    }

    public static let empty = ConnectivityProbeConfiguration()

    public var trimmedLoopbackHost: String {
        loopbackHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedCustomTCPHost: String {
        customTCPHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedGatewayHost: String {
        gatewayHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasCustomTCPTarget: Bool {
        !trimmedCustomTCPHost.isEmpty && (1...65_535).contains(customTCPPort)
    }

    public var hasGateway: Bool {
        !trimmedGatewayHost.isEmpty
    }

    public var hasLocalSocks: Bool { (1...65_535).contains(localSocksPort) }

    public var hasLocalHTTPProxy: Bool { (1...65_535).contains(localHTTPProxyPort) }

    public static func isValidPort(_ port: Int) -> Bool {
        port == 0 || (1...65_535).contains(port)
    }

    /// Hostnames and IPv4 literals only; no scheme, path, port or whitespace.
    public static func isValidHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.count <= 253, !host.contains(" "), !host.contains("/") else {
            return false
        }
        if host.contains(":") {
            // IPv6 literals are accepted only in bracketed-free form without zone identifiers.
            return host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return !host.hasPrefix(".") && !host.hasSuffix(".")
    }

    public func validationMessage() -> String? {
        if !trimmedLoopbackHost.isEmpty, !Self.isValidHost(trimmedLoopbackHost) {
            return NSLocalizedString("diagnostics.config.invalid_loopback_host", comment: "")
        }
        if !trimmedCustomTCPHost.isEmpty {
            guard Self.isValidHost(trimmedCustomTCPHost) else {
                return NSLocalizedString("diagnostics.config.invalid_custom_host", comment: "")
            }
            guard (1...65_535).contains(customTCPPort) else {
                return NSLocalizedString("diagnostics.config.invalid_custom_port", comment: "")
            }
        } else if customTCPPort != 0 {
            return NSLocalizedString("diagnostics.config.invalid_custom_port", comment: "")
        }
        if !trimmedGatewayHost.isEmpty, !Self.isValidHost(trimmedGatewayHost) {
            return NSLocalizedString("diagnostics.config.invalid_gateway", comment: "")
        }
        if !Self.isValidPort(localSocksPort) || !Self.isValidPort(localHTTPProxyPort) {
            return NSLocalizedString("diagnostics.config.invalid_local_port", comment: "")
        }
        return nil
    }
}

// MARK: - Console session

public enum ConnectivityConsoleState: Sendable, Equatable, Hashable {
    case idle
    case connecting
    case streaming
    case stopping
    case stopped
    case failed(String)

    public var isRunning: Bool {
        self == .connecting || self == .streaming
    }
}

public struct ConnectivityConsoleSnapshot: Sendable, Equatable, Hashable {
    public let state: ConnectivityConsoleState
    public let message: String?
    public let pairingPathPresent: Bool
    public let targetHosts: [String]
    public let ingestedLines: Int
    public let capturedSounds: Int
    public let startedAt: Date?
    public let lastLineAt: Date?
    public let keepAliveActive: Bool
    public let bonjourServiceID: String?
    public let bonjourPort: UInt16?
    public let transportAvailable: Bool
    public let activeGeneration: UInt64
    public let rejectedStaleCallbacks: Int

    public init(
        state: ConnectivityConsoleState = .idle,
        message: String? = nil,
        pairingPathPresent: Bool = false,
        targetHosts: [String] = [],
        ingestedLines: Int = 0,
        capturedSounds: Int = 0,
        startedAt: Date? = nil,
        lastLineAt: Date? = nil,
        keepAliveActive: Bool = false,
        bonjourServiceID: String? = nil,
        bonjourPort: UInt16? = nil,
        transportAvailable: Bool = false,
        activeGeneration: UInt64 = 0,
        rejectedStaleCallbacks: Int = 0
    ) {
        self.state = state
        self.message = message
        self.pairingPathPresent = pairingPathPresent
        self.targetHosts = targetHosts
        self.ingestedLines = ingestedLines
        self.capturedSounds = capturedSounds
        self.startedAt = startedAt
        self.lastLineAt = lastLineAt
        self.keepAliveActive = keepAliveActive
        self.bonjourServiceID = bonjourServiceID
        self.bonjourPort = bonjourPort
        self.transportAvailable = transportAvailable
        self.activeGeneration = activeGeneration
        self.rejectedStaleCallbacks = rejectedStaleCallbacks
    }
}

// MARK: - Session log

public enum ConnectivityLogLevel: String, Sendable, Equatable, Hashable, Codable {
    case info
    case warning
    case failure
}

public struct ConnectivityLogEntry: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let sequence: Int
    public let timestamp: Date
    public let category: String
    public let level: ConnectivityLogLevel
    public let message: String

    public var id: Int { sequence }

    public init(
        sequence: Int,
        timestamp: Date,
        category: String,
        level: ConnectivityLogLevel,
        message: String
    ) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
    }
}

/// The six anomaly signals written to the capped report that is offered on the next launch.
public enum ConnectivityAnomalyKind: String, Sendable, CaseIterable, Equatable, Hashable, Codable {
    case pairingFailure
    case consoleUnavailable
    case captureTimeout
    case probeFailure
    case importValidation
    case intentRejected

    public var titleKey: String { "diagnostics.anomaly.\(rawValue)" }
}

public struct ConnectivityAnomalyRecord: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    public let kind: ConnectivityAnomalyKind
    public let recordedAt: Date
    public let detail: String

    public init(
        id: UUID = UUID(),
        kind: ConnectivityAnomalyKind,
        recordedAt: Date = Date(),
        detail: String
    ) {
        self.id = id
        self.kind = kind
        self.recordedAt = recordedAt
        self.detail = detail
    }
}

public struct ConnectivityAnomalyReport: Codable, Sendable, Equatable, Hashable {
    public static let maxBytes = 256 * 1024

    public let createdAt: Date
    public let records: [ConnectivityAnomalyRecord]

    public init(createdAt: Date = Date(), records: [ConnectivityAnomalyRecord]) {
        self.createdAt = createdAt
        self.records = records
    }

    public var isEmpty: Bool { records.isEmpty }
}
