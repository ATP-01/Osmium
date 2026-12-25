// SPDX-License-Identifier: GPL-3.0-only
// Reuses SBCatalog (.camera domain) and DeviceFilter from Facet (SpringBoard.swift).
import Foundation

public struct CameraPatch: Codable, Sendable, Equatable, Hashable {
    /// Desired on/off state keyed by primary camera preference key.
    public var states: [String: Bool]

    public init(states: [String: Bool] = [:]) {
        self.states = states
    }

    public mutating func set(_ key: String, enabled: Bool) {
        states[key] = enabled
    }

    public var isEmpty: Bool {
        states.isEmpty
    }
}

public struct CameraPatchSnapshot: Sendable, Equatable {
    public let availableTweaks: [PreferenceTweakDescriptor]
    public let states: [String: Bool]
    public let hasBackup: Bool

    public init(
        availableTweaks: [PreferenceTweakDescriptor],
        states: [String: Bool],
        hasBackup: Bool
    ) {
        self.availableTweaks = availableTweaks
        self.states = states
        self.hasBackup = hasBackup
    }
}

public protocol CameraPatchEngineProtocol: Sendable {
    func availableTweaks() -> [PreferenceTweakDescriptor]
    func load() async throws -> CameraPatchSnapshot
    func previewMutations(
        for patch: CameraPatch,
        baseline: [String: Bool]?
    ) throws -> [String: PreferenceMutation]
    func apply(_ patch: CameraPatch, baseline: [String: Bool]?) async throws -> PreferenceDomainWriteResult
    func restoreOriginal() async throws -> PreferenceDomainWriteResult
}
