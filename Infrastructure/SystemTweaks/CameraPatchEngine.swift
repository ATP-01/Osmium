// SPDX-License-Identifier: GPL-3.0-only
// Reuses SBCatalog (.camera domain) and DeviceFilter from Facet (SpringBoard.swift).
import Foundation

/// Camera preference engine built directly on `PreferenceCatalog` (`.camera` domain),
/// `DeviceFilter`, and `PreferenceDomainRepository`.
public final class CameraPatchEngine: CameraPatchEngineProtocol {
    private let repository: any PreferenceRepositoryProtocol
    private let environment: DeviceEnvironment

    public init(
        repository: any PreferenceRepositoryProtocol,
        environment: DeviceEnvironment = .current
    ) {
        self.repository = repository
        self.environment = environment
    }

    public func availableTweaks() -> [PreferenceTweakDescriptor] {
        PreferenceCatalog.availableTweaks(in: environment, domains: [.camera])
    }

    public func load() async throws -> CameraPatchSnapshot {
        let tweaks = availableTweaks()
        let dict = try await repository.readDictionary(for: .camera)
        var states: [String: Bool] = [:]
        states.reserveCapacity(tweaks.count)
        for tweak in tweaks {
            states[tweak.key] = tweak.matches(in: dict)
        }
        let hasBackup = await repository.hasOriginalSnapshot(for: .camera)
        return CameraPatchSnapshot(availableTweaks: tweaks, states: states, hasBackup: hasBackup)
    }

    public func previewMutations(
        for patch: CameraPatch,
        baseline: [String: Bool]? = nil
    ) throws -> [String: PreferenceMutation] {
        let eligible = Dictionary(uniqueKeysWithValues: availableTweaks().map { ($0.key, $0) })
        var mutations: [String: PreferenceMutation] = [:]

        for (key, desired) in patch.states {
            guard let descriptor = eligible[key] else {
                throw SystemTweaksError.validationFailed(
                    "Camera preference '\(key)' is not available on OS \(environment.osMajor) / iPhone major \(environment.iPhoneMajor.map(String.init) ?? "non-iPhone")."
                )
            }
            if let baseline, baseline[key] == desired {
                continue
            }
            if desired {
                mutations[descriptor.key] = .set(descriptor.effectiveOnValue)
                for companion in descriptor.companionKeys {
                    mutations[companion] = .set(.boolean(true))
                }
            } else {
                mutations[descriptor.key] = .remove
                for companion in descriptor.companionKeys {
                    mutations[companion] = .remove
                }
            }
        }

        return mutations
    }

    public func apply(
        _ patch: CameraPatch,
        baseline: [String: Bool]? = nil
    ) async throws -> PreferenceDomainWriteResult {
        let mutations = try previewMutations(for: patch, baseline: baseline)
        return try await repository.write(
            domain: .camera,
            mutations: mutations,
            note: "Apply Camera preferences (\(mutations.count) key(s))"
        )
    }

    public func restoreOriginal() async throws -> PreferenceDomainWriteResult {
        try await repository.restoreDomain(.camera)
    }
}
