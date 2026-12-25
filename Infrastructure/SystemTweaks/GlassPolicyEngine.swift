// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (LiquidGlassTool.swift).
import Foundation

/// Applies and restores Liquid Glass policy preferences via `PreferenceDomainRepository`.
///
/// Facet semantics (upstream): `.GlobalPreferences` is the primary
/// domain for every key, SB* included. On iOS 27 sandbox installs
/// `com.apple.springboard.plist` is not writable (TrollStore only), so
/// the springboard domain is written best-effort afterwards and its
/// failure never aborts or masks the verified Global write. Some SB*
/// keys may be ignored by the system on iOS 27.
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

    /// Live state from the primary Global domain (Facet semantics):
    /// a toggle is on when its key and companions are set in
    /// `.GlobalPreferences`. The springboard domain is not consulted;
    /// on iOS 27 sandbox it cannot be written, so requiring it made
    /// every SB* toggle load as off forever.
    public func load() async throws -> GlassPolicyState {
        let global = try await repository.readDictionary(for: .globalPreferences)
        var toggles: [String: Bool] = [:]
        for item in GlassPolicyCatalog.allSwitches {
            var isOn = global[item.key]?.boolValue == true
            for companion in item.companionKeys {
                isOn = isOn && global[companion]?.boolValue == true
            }
            toggles[item.key] = isOn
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
            // Global is primary; springboard SB* entries are the
            // best-effort secondary write.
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
        // Global primary, verified. Springboard best-effort after: on
        // iOS 27 sandbox it is unwritable, and its failure must not
        // abort the Global write (previous order made Glass unusable).
        if !globalChanges.isEmpty {
            results.append(try await writeVerified(
                domain: .globalPreferences,
                mutations: globalChanges,
                note: "Apply Liquid Glass policy (.GlobalPreferences)"
            ))
        }
        if !sbChanges.isEmpty, environment.springboardDomainWritable,
           let sbResult = try? await writeVerified(
               domain: .springboard,
               mutations: sbChanges,
               note: "Apply Liquid Glass SB* policy (com.apple.springboard)"
           ) {
            results.append(sbResult)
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
            domain: .globalPreferences,
            mutations: globalReset,
            note: "Reset Liquid Glass keys to defaults"
        ))
        if environment.springboardDomainWritable,
           let sbResult = try? await writeVerified(
            domain: .springboard,
            mutations: sbReset,
            note: "Reset Liquid Glass SB* keys to defaults"
        ) {
            results.append(sbResult)
        }
        return results
    }

    public func restoreOriginal() async throws -> [PreferenceDomainWriteResult] {
        // Attempt both domains even if one fails, then surface the first
        // real error; a partial restore is never reported as verified.
        var results: [PreferenceDomainWriteResult] = []
        var firstError: Error?
        for domain in [PreferenceDomain.springboard, .globalPreferences] {
            if domain == .springboard && !environment.springboardDomainWritable { continue }
            guard await repository.hasOriginalSnapshot(for: domain) else { continue }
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
