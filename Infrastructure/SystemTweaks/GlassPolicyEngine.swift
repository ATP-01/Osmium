// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (LiquidGlassTool.swift).
import Foundation

/// Applies and restores Liquid Glass policy preferences via `PreferenceDomainRepository`
/// (`.GlobalPreferences` and `.springboard` mirroring for `SB*` keys when writable).
public final class GlassPolicyEngine: GlassPolicyEngineProtocol {
    private let repository: any PreferenceRepositoryProtocol
    private let environment: DeviceEnvironment

    public init(
        repository: any PreferenceRepositoryProtocol,
        environment: DeviceEnvironment = .current
    ) {
        self.repository = repository
        self.environment = environment
    }

    public func load() async throws -> GlassPolicyState {
        let dict = try await repository.readDictionary(for: .globalPreferences)
        var toggles: [String: Bool] = [:]
        for item in GlassPolicyCatalog.allSwitches {
            toggles[item.key] = dict[item.key]?.boolValue == true
        }
        let specVal = dict[GlassPolicyCatalog.specularOpacityKey]?.doubleValue
        let borderVal = dict[GlassPolicyCatalog.borderOpacityKey]?.doubleValue
        return GlassPolicyState(
            toggles: toggles,
            customSpecularOpacity: specVal != nil,
            specularOpacity: specVal ?? GlassPolicyCatalog.defaultSpecularOpacity,
            customBorderOpacity: borderVal != nil,
            borderOpacity: borderVal ?? GlassPolicyCatalog.defaultBorderOpacity
        )
    }

    public func previewMutations(
        for desired: GlassPolicyState,
        baseline: GlassPolicyState?
    ) throws -> (global: [String: PreferenceMutation], springboard: [String: PreferenceMutation]) {
        let base = baseline ?? GlassPolicyState()
        let specVal = try desired.normalizedSpecularOpacity()
        let borderVal = try desired.normalizedBorderOpacity()
        let alsoWriteSpringBoard = environment.springboardDomainWritable

        var globalChanges: [String: PreferenceMutation] = [:]
        var sbChanges: [String: PreferenceMutation] = [:]

        for item in GlassPolicyCatalog.allSwitches {
            let desiredOn = desired.toggles[item.key] == true
            let baseOn = base.toggles[item.key] == true
            guard baseline == nil || desiredOn != baseOn else { continue }

            let mutation: PreferenceMutation = desiredOn ? .set(.boolean(true)) : .remove
            globalChanges[item.key] = mutation
            for companion in item.companionKeys {
                globalChanges[companion] = mutation
            }

            if alsoWriteSpringBoard && item.key.hasPrefix("SB") {
                sbChanges[item.key] = mutation
                for companion in item.companionKeys where companion.hasPrefix("SB") {
                    sbChanges[companion] = mutation
                }
            }
        }

        if baseline == nil || desired.customSpecularOpacity != base.customSpecularOpacity
            || (desired.customSpecularOpacity && abs(specVal - base.specularOpacity) > 0.001) {
            globalChanges[GlassPolicyCatalog.specularOpacityKey] = desired.customSpecularOpacity
                ? .set(.real(specVal))
                : .remove
        }

        if baseline == nil || desired.customBorderOpacity != base.customBorderOpacity
            || (desired.customBorderOpacity && abs(borderVal - base.borderOpacity) > 0.001) {
            globalChanges[GlassPolicyCatalog.borderOpacityKey] = desired.customBorderOpacity
                ? .set(.real(borderVal))
                : .remove
        }

        return (globalChanges, sbChanges)
    }

    public func apply(
        _ desired: GlassPolicyState,
        baseline: GlassPolicyState? = nil
    ) async throws -> [PreferenceDomainWriteResult] {
        let effectiveBaseline: GlassPolicyState
        if let baseline {
            effectiveBaseline = baseline
        } else {
            effectiveBaseline = try await load()
        }

        let (globalChanges, sbChanges) = try previewMutations(for: desired, baseline: effectiveBaseline)
        var results: [PreferenceDomainWriteResult] = []
        if !globalChanges.isEmpty {
            let res = try await repository.write(
                domain: .globalPreferences,
                mutations: globalChanges,
                note: "Apply Liquid Glass policy (.GlobalPreferences)"
            )
            results.append(res)
        }
        if !sbChanges.isEmpty {
            let res = try await repository.write(
                domain: .springboard,
                mutations: sbChanges,
                note: "Mirror Liquid Glass SB* policy (com.apple.springboard)"
            )
            results.append(res)
        }
        return results
    }

    public func resetToSystemDefaults() async throws -> [PreferenceDomainWriteResult] {
        var globalReset: [String: PreferenceMutation] = [:]
        var sbReset: [String: PreferenceMutation] = [:]

        for item in GlassPolicyCatalog.allSwitches {
            globalReset[item.key] = .remove
            for companion in item.companionKeys {
                globalReset[companion] = .remove
            }
            if environment.springboardDomainWritable && item.key.hasPrefix("SB") {
                sbReset[item.key] = .remove
                for companion in item.companionKeys where companion.hasPrefix("SB") {
                    sbReset[companion] = .remove
                }
            }
        }
        globalReset[GlassPolicyCatalog.specularOpacityKey] = .remove
        globalReset[GlassPolicyCatalog.borderOpacityKey] = .remove

        var results: [PreferenceDomainWriteResult] = []
        results.append(
            try await repository.write(
                domain: .globalPreferences,
                mutations: globalReset,
                note: "Reset Liquid Glass keys to defaults"
            )
        )
        if !sbReset.isEmpty {
            results.append(
                try await repository.write(
                    domain: .springboard,
                    mutations: sbReset,
                    note: "Reset Liquid Glass SB* keys to defaults"
                )
            )
        }
        return results
    }

    public func restoreOriginal() async throws -> [PreferenceDomainWriteResult] {
        var results: [PreferenceDomainWriteResult] = []
        if await repository.hasOriginalSnapshot(for: .globalPreferences) {
            results.append(try await repository.restoreDomain(.globalPreferences))
        }
        if environment.springboardDomainWritable, await repository.hasOriginalSnapshot(for: .springboard) {
            results.append(try await repository.restoreDomain(.springboard))
        }
        return results
    }
}
