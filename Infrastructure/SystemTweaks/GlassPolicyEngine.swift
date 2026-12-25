// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (LiquidGlassTool.swift).
import Foundation

/// Applies and restores Liquid Glass policy preferences via `PreferenceDomainRepository`.
///
/// Domain ownership is the whole point of this engine: SpringBoard reads its
/// `SB*` keys from `com.apple.springboard`, not from `.GlobalPreferences`, on
/// every supported iOS version. `SB*` keys are therefore primary-written to
/// the springboard domain (through the repository's authorized Library
/// lease) and only mirrored into `.GlobalPreferences` for legacy readers and
/// stale-key cleanup. There is no OS-version gate that skips the springboard
/// domain: if that write or its readback verification fails, the real error
/// is thrown and nothing is reported as verified.
public final class GlassPolicyEngine: GlassPolicyEngineProtocol {
    private let repository: any PreferenceRepositoryProtocol
    /// Retained for initializer compatibility. It no longer gates the
    /// springboard domain — writability is probed by the real write.
    private let environment: DeviceEnvironment

    public init(
        repository: any PreferenceRepositoryProtocol,
        environment: DeviceEnvironment = .current
    ) {
        self.repository = repository
        self.environment = environment
    }

    /// Merged live state. An `SB*` toggle is only "on" when the
    /// springboard primary, the `.GlobalPreferences` mirror and every
    /// companion key agree; divergence loads as off so toggling it on
    /// rewrites (repairs) both domains instead of Apply seeing no
    /// change. All other keys live in `.GlobalPreferences` with their
    /// companions.
    public func load() async throws -> GlassPolicyState {
        let global = try await repository.readDictionary(for: .globalPreferences)
        let springboard = try await repository.readDictionary(for: .springboard)
        var toggles: [String: Bool] = [:]
        for item in GlassPolicyCatalog.allSwitches {
            if item.key.hasPrefix("SB") {
                var isOn = springboard[item.key]?.boolValue == true
                    && global[item.key]?.boolValue == true
                for companion in item.companionKeys {
                    isOn = isOn && global[companion]?.boolValue == true
                    if companion.hasPrefix("SB") {
                        isOn = isOn && springboard[companion]?.boolValue == true
                    }
                }
                toggles[item.key] = isOn
            } else {
                var isOn = global[item.key]?.boolValue == true
                for companion in item.companionKeys {
                    isOn = isOn && global[companion]?.boolValue == true
                }
                toggles[item.key] = isOn
            }
        }
        let specVal = global[GlassPolicyCatalog.specularOpacityKey]?.doubleValue
        let borderVal = global[GlassPolicyCatalog.borderOpacityKey]?.doubleValue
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

        var globalChanges: [String: PreferenceMutation] = [:]
        var sbChanges: [String: PreferenceMutation] = [:]

        for item in GlassPolicyCatalog.allSwitches {
            let desiredOn = desired.toggles[item.key] == true
            let baseOn = base.toggles[item.key] == true
            guard baseline == nil || desiredOn != baseOn else { continue }

            let mutation: PreferenceMutation = desiredOn ? .set(.boolean(true)) : .remove
            // Primary target for SB* keys is com.apple.springboard; the
            // .GlobalPreferences entry below is only a mirror/cleanup.
            if item.key.hasPrefix("SB") {
                sbChanges[item.key] = mutation
                for companion in item.companionKeys where companion.hasPrefix("SB") {
                    sbChanges[companion] = mutation
                }
            }
            globalChanges[item.key] = mutation
            for companion in item.companionKeys {
                globalChanges[companion] = mutation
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
        // SpringBoard domain first: it is the primary target for SB* keys, so
        // its failure aborts before the .GlobalPreferences mirror can make
        // the change look applied. Each domain is read back and verified
        // against its own mutations before the next one is attempted.
        if !sbChanges.isEmpty {
            results.append(try await writeVerified(
                domain: .springboard,
                mutations: sbChanges,
                note: "Apply Liquid Glass SB* policy (com.apple.springboard)"
            ))
        }
        if !globalChanges.isEmpty {
            results.append(try await writeVerified(
                domain: .globalPreferences,
                mutations: globalChanges,
                note: "Apply Liquid Glass policy (.GlobalPreferences)"
            ))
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
            if item.key.hasPrefix("SB") {
                sbReset[item.key] = .remove
                for companion in item.companionKeys where companion.hasPrefix("SB") {
                    sbReset[companion] = .remove
                }
            }
        }
        globalReset[GlassPolicyCatalog.specularOpacityKey] = .remove
        globalReset[GlassPolicyCatalog.borderOpacityKey] = .remove

        var results: [PreferenceDomainWriteResult] = []
        results.append(try await writeVerified(
            domain: .springboard,
            mutations: sbReset,
            note: "Reset Liquid Glass SB* keys to defaults"
        ))
        results.append(try await writeVerified(
            domain: .globalPreferences,
            mutations: globalReset,
            note: "Reset Liquid Glass keys to defaults"
        ))
        return results
    }

    public func restoreOriginal() async throws -> [PreferenceDomainWriteResult] {
        // Attempt both domains even if one fails, then surface the first
        // real error; a partial restore is never reported as verified.
        var results: [PreferenceDomainWriteResult] = []
        var firstError: Error?
        for domain in [PreferenceDomain.springboard, .globalPreferences]
        where await repository.hasOriginalSnapshot(for: domain) {
            do {
                results.append(try await repository.restoreDomain(domain))
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return results
    }

    // MARK: - Verified writes

    /// Writes one domain through the repository, then reads that same domain
    /// back and checks every mutation landed. The repository's own
    /// post-write check only proves the file is a parseable binary plist, so
    /// value-level verification has to happen here, per target domain.
    private func writeVerified(
        domain: PreferenceDomain,
        mutations: [String: PreferenceMutation],
        note: String
    ) async throws -> PreferenceDomainWriteResult {
        let result = try await repository.write(domain: domain, mutations: mutations, note: note)
        let readback = try await repository.readDictionary(for: domain)
        var mismatched: [String] = []
        for (key, mutation) in mutations {
            switch mutation {
            case .remove:
                if readback[key] != nil { mismatched.append(key) }
            case .set(let expected):
                guard let actual = readback[key], Self.valuesMatch(actual, expected) else {
                    mismatched.append(key)
                    continue
                }
            }
        }
        guard mismatched.isEmpty else {
            throw SystemTweaksError.writeVerificationFailed(
                "Liquid Glass write to \(domain.rawValue) did not verify for: "
                    + mismatched.sorted().joined(separator: ", ")
            )
        }
        return result
    }

    private static func valuesMatch(_ actual: PlistTypedValue, _ expected: PlistTypedValue) -> Bool {
        if let expectedBool = expected.boolValue {
            return actual.boolValue == expectedBool
        }
        if let expectedDouble = expected.doubleValue {
            guard let actualDouble = actual.doubleValue else { return false }
            return abs(actualDouble - expectedDouble) < 0.000_001
        }
        return actual == expected
    }
}
