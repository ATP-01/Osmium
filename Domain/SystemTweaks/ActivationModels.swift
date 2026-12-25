// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum ActivationRequirement: Codable, Sendable, Equatable, Hashable {
    case immediate
    case relaunchApp(String)
    case respring
    case rebootDaemon
    case rebootRequired(forbidsRespring: Bool)

    public var allowsRespring: Bool {
        switch self {
        case .rebootRequired(let forbidsRespring):
            return !forbidsRespring
        default:
            return true
        }
    }

    public var suggestsRespring: Bool {
        self == .respring
    }
}

public struct SpringBoardRefreshPolicy: Codable, Sendable, Equatable, Hashable {
    public let startTimeoutSeconds: TimeInterval
    public let executionTimeoutSeconds: TimeInterval
    public let requiresCommittedReceipt: Bool

    public init(
        startTimeoutSeconds: TimeInterval = 10,
        executionTimeoutSeconds: TimeInterval = 20,
        requiresCommittedReceipt: Bool = true
    ) {
        self.startTimeoutSeconds = startTimeoutSeconds
        self.executionTimeoutSeconds = executionTimeoutSeconds
        self.requiresCommittedReceipt = requiresCommittedReceipt
    }

    public static let standard = SpringBoardRefreshPolicy()
}

public struct ActivationReport: Sendable, Equatable, Hashable {
    public let requirement: ActivationRequirement
    public let flushedDomains: [String]
    public let postedNotifications: [String]
    public let probedGlobalKey: String?

    public init(
        requirement: ActivationRequirement,
        flushedDomains: [String] = [],
        postedNotifications: [String] = [],
        probedGlobalKey: String? = nil
    ) {
        self.requirement = requirement
        self.flushedDomains = flushedDomains
        self.postedNotifications = postedNotifications
        self.probedGlobalKey = probedGlobalKey
    }
}

public protocol ActivationTransportProtocol: Sendable {
    func flushPreferencesCache(domainIdentifier: String, isGlobalAnyApplication: Bool)
    func postDarwinNotification(name: String)
    func probeGlobalPreference(key: String)
}

public protocol ActivationServiceProtocol: Sendable {
    var refreshPolicy: SpringBoardRefreshPolicy { get }

    func flushBeforeRead(domain: PreferenceDomain)
    func activateAfterWrite(
        domains: Set<PreferenceDomain>,
        changedGlobalProbeKey: String?
    ) -> ActivationReport
    func requirement(for domains: Set<PreferenceDomain>) -> ActivationRequirement
    func validateRespringAllowed(after requirement: ActivationRequirement) throws
}
