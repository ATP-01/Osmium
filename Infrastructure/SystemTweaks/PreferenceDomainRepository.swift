// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (PlistStore.swift, SpringBoard.swift, AirDropTool.swift, WatchPairingTool.swift),
// GestaltX (SystemSettingsStore.swift), and Regitela (Supervised.swift).
import Foundation

/// Direct system preference & configuration-profile repository.
/// Always reads and writes caller-authorized URLs through Osmium transactions;
/// never redirects system domains into `UserDefaults`.
public actor PreferenceDomainRepository: PreferenceRepositoryProtocol {
    private struct ProfileLedger: Codable {
        let version: Int
        var originals: [String: OriginalPlistEntry]
        var fileExisted: [String: Bool]
    }

    private let preferencesDirectoryURL: URL
    private let configurationProfilesDirectoryURL: URL?
    private let storageDirectory: URL
    private let executor: AuthorizedFileTransactionExecutor
    private let activationService: any ActivationServiceProtocol
    private let writeStrategy: AuthorizedWriteStrategy

    public init(
        preferencesDirectoryURL: URL,
        configurationProfilesDirectoryURL: URL? = nil,
        storageDirectory: URL,
        executor: AuthorizedFileTransactionExecutor,
        activationService: any ActivationServiceProtocol = ActivationService(),
        writeStrategy: AuthorizedWriteStrategy = .atomicReplace
    ) {
        self.preferencesDirectoryURL = preferencesDirectoryURL.standardizedFileURL
        self.configurationProfilesDirectoryURL = configurationProfilesDirectoryURL?.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.executor = executor
        self.activationService = activationService
        self.writeStrategy = writeStrategy
    }

    public func domainURL(for domain: PreferenceDomain) -> URL {
        preferencesDirectoryURL.appendingPathComponent(domain.fileName, isDirectory: false)
    }

    public func configurationProfileURL(for target: ConfigurationProfileTarget) throws -> URL {
        guard let root = configurationProfilesDirectoryURL else {
            throw SystemTweaksError.accessDenied("ConfigurationProfiles directory URL was not authorized.")
        }
        return root.appendingPathComponent(target.fileName, isDirectory: false)
    }

    private func snapshotURL(for domain: PreferenceDomain) -> URL {
        storageDirectory
            .appendingPathComponent("PreferenceOriginals", isDirectory: true)
            .appendingPathComponent("\(domain.rawValue).originals.plist", isDirectory: false)
    }

    private func profileLedgerURL() -> URL {
        storageDirectory
            .appendingPathComponent("ConfigurationProfiles", isDirectory: true)
            .appendingPathComponent("OriginalValues.plist", isDirectory: false)
    }

    private func asset(for domain: PreferenceDomain) -> Asset {
        Asset(
            id: "preference-domain:\(domain.rawValue)",
            kind: .preferenceDomain,
            logicalKey: domainURL(for: domain).path
        )
    }

    private func asset(for profile: ConfigurationProfileTarget, url: URL) -> Asset {
        Asset(
            id: "configuration-profile:\(profile.rawValue)",
            kind: .preferenceDomain,
            logicalKey: url.path
        )
    }

    // MARK: - PreferenceDomain Read / Write / Restore

    public func readDictionary(for domain: PreferenceDomain) async throws -> [String: PlistTypedValue] {
        activationService.flushBeforeRead(domain: domain)
        let raw = try readRawDictionary(at: domainURL(for: domain))
        var result: [String: PlistTypedValue] = [:]
        result.reserveCapacity(raw.count)
        for (key, value) in raw {
            result[key] = try PlistTypedValue(rawValue: value)
        }
        return result
    }

    public func hasOriginalSnapshot(for domain: PreferenceDomain) async -> Bool {
        FileManager().fileExists(atPath: snapshotURL(for: domain).path)
    }

    public func write(
        domain: PreferenceDomain,
        mutations: [String: PreferenceMutation],
        note: String? = nil
    ) async throws -> PreferenceDomainWriteResult {
        guard !mutations.isEmpty else {
            return PreferenceDomainWriteResult(
                domain: domain,
                receipt: nil,
                activation: ActivationReport(requirement: .immediate)
            )
        }
        return try await performDomainWrite(
            domain: domain,
            mutations: mutations,
            captureOriginals: true,
            note: note ?? "Preference edit \(domain.rawValue)"
        )
    }

    public func applyTweaks(
        _ desiredStates: [String: Bool],
        domains: Set<PreferenceDomain> = Set(PreferenceDomain.allCases),
        environment: DeviceEnvironment = .current
    ) async throws -> [PreferenceDomainWriteResult] {
        let eligibleTweaks = PreferenceCatalog.availableTweaks(in: environment, domains: domains)
        var perDomainMutations: [PreferenceDomain: [String: PreferenceMutation]] = [:]

        for tweak in eligibleTweaks {
            guard let desired = desiredStates[tweak.key] else { continue }
            let targetDomains = tweak.targetDomains(in: environment).filter { domains.contains($0) }
            for domain in targetDomains {
                var mutations = perDomainMutations[domain] ?? [:]
                if desired {
                    mutations[tweak.key] = .set(tweak.effectiveOnValue)
                    for companion in tweak.companionKeys {
                        mutations[companion] = .set(.boolean(true))
                    }
                } else {
                    mutations[tweak.key] = .remove
                    for companion in tweak.companionKeys {
                        mutations[companion] = .remove
                    }
                }
                perDomainMutations[domain] = mutations
            }
        }

        let orderedDomains = PreferenceDomain.allCases.filter { perDomainMutations[$0]?.isEmpty == false }
        var results: [PreferenceDomainWriteResult] = []
        for domain in orderedDomains {
            guard let mutations = perDomainMutations[domain], !mutations.isEmpty else { continue }
            do {
                let result = try await performDomainWrite(
                    domain: domain,
                    mutations: mutations,
                    captureOriginals: true,
                    note: "Apply tweaks to \(domain.rawValue)"
                )
                results.append(result)
            } catch {
                if results.isEmpty { throw error }
                let applied = results.map(\.domain.rawValue).joined(separator: ", ")
                throw SystemTweaksError.writeVerificationFailed(
                    "Partially applied to \(applied); \(domain.rawValue) failed: \(error.localizedDescription)")
            }
        }
        return results
    }

    public func restoreDomain(_ domain: PreferenceDomain) async throws -> PreferenceDomainWriteResult {
        let originals = try loadOriginalSnapshot(for: domain)
        guard !originals.isEmpty else {
            return PreferenceDomainWriteResult(
                domain: domain,
                receipt: nil,
                activation: ActivationReport(requirement: .immediate)
            )
        }

        var mutations: [String: PreferenceMutation] = [:]
        for (key, entry) in originals {
            switch entry {
            case .absent:
                mutations[key] = .remove
            case .present(let value):
                mutations[key] = .set(value)
            }
        }

        let result = try await performDomainWrite(
            domain: domain,
            mutations: mutations,
            captureOriginals: false,
            note: "Restore original keys in \(domain.rawValue)"
        )

        let url = snapshotURL(for: domain)
        if FileManager().fileExists(atPath: url.path) {
            try FileManager().removeItem(at: url)
        }
        return result
    }

    private func performDomainWrite(
        domain: PreferenceDomain,
        mutations: [String: PreferenceMutation],
        captureOriginals: Bool,
        note: String
    ) async throws -> PreferenceDomainWriteResult {
        activationService.flushBeforeRead(domain: domain)
        let targetURL = domainURL(for: domain)
        let currentState = try executor.readSnapshot(at: targetURL)
        var dict = try decodePlistDictionary(from: currentState.data, url: targetURL)

        if captureOriginals {
            try recordOriginals(domain: domain, keys: Array(mutations.keys), currentDictionary: dict)
        }

        for (key, mutation) in mutations {
            switch mutation {
            case .set(let typed):
                dict[key] = try typed.decodeRaw()
            case .remove:
                dict.removeValue(forKey: key)
            }
        }

        let encoded = try encodeValidatedBinaryPlist(dict, fileName: domain.fileName)
        let request = AuthorizedWriteRequest(
            asset: asset(for: domain),
            targetURL: targetURL,
            targetData: encoded,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: note,
            postWriteValidator: { rereadData in
                guard let rereadData, rereadData.starts(with: Data("bplist00".utf8)) else {
                    throw SystemTweaksError.writeVerificationFailed("Preference file \(domain.fileName) is not a valid binary plist.")
                }
                _ = try Self.parseDictionary(rereadData, fileName: domain.fileName)
            }
        )

        let receipt = try await executor.commit(request)
        let probeKey = domain == .globalPreferences ? mutations.keys.sorted().first : nil
        let activation = activationService.activateAfterWrite(
            domains: [domain],
            changedGlobalProbeKey: probeKey
        )
        return PreferenceDomainWriteResult(domain: domain, receipt: receipt, activation: activation)
    }

    // MARK: - AirDrop & Watch Pairing Policies

    public func loadAirDropPolicy() async throws -> AirDropPolicy {
        let dict = try await readDictionary(for: .sharingd)
        let unlimited = dict[AirDropPolicy.overrideKey]?.boolValue == true
        let mode = dict[AirDropPolicy.discoverableKey]?.stringValue ?? ""
        return AirDropPolicy(
            unlimitedEveryone: unlimited,
            switchDiscoverableToEveryoneNow: mode == "Everyone",
            currentDiscoverableMode: mode
        )
    }

    public func applyAirDropPolicy(_ policy: AirDropPolicy) async throws -> PreferenceDomainWriteResult {
        try await write(
            domain: .sharingd,
            mutations: policy.mutations(),
            note: "Update AirDrop policy"
        )
    }

    public func restoreAirDropPolicy() async throws -> PreferenceDomainWriteResult {
        try await restoreDomain(.sharingd)
    }

    public func loadWatchPairingPolicy() async throws -> WatchPairingPolicy {
        let dict = try await readDictionary(for: .nanoRegistry)
        let maxVer = dict[WatchPairingPolicy.maxVerKey]?.int64Value.map(Int.init)
        let minVer = dict[WatchPairingPolicy.minVerKey]?.int64Value.map(Int.init)
        let chips = dict[WatchPairingPolicy.eolChipIDsKey]?.stringValue
        let newerOn = (maxVer ?? 0) > 27
        let legacyOn = (minVer == 1) || (chips == "")
        return WatchPairingPolicy(
            unlockNewerWatchOS: newerOn,
            maxVersion: newerOn ? (maxVer ?? WatchPairingPolicy.defaultMaxVersion) : WatchPairingPolicy.defaultMaxVersion,
            unlockLegacyWatches: legacyOn
        )
    }

    public func applyWatchPairingPolicy(_ policy: WatchPairingPolicy) async throws -> PreferenceDomainWriteResult {
        let mutations = try policy.validatedMutations()
        return try await write(
            domain: .nanoRegistry,
            mutations: mutations,
            note: "Update Watch pairing compatibility"
        )
    }

    public func restoreWatchPairingPolicy() async throws -> PreferenceDomainWriteResult {
        try await restoreDomain(.nanoRegistry)
    }

    // MARK: - Configuration Profiles (Lock Screen Footnote & Supervised Mode)

    public func loadLockScreenFootnote() async throws -> OriginalPlistEntry {
        let url = try configurationProfileURL(for: .sharedDeviceConfiguration)
        let dict = try readRawDictionary(at: url)
        return try OriginalPlistEntry(rawValue: dict[LockScreenFootnotePolicy.key])
    }

    public func applyLockScreenFootnote(_ policy: LockScreenFootnotePolicy) async throws -> (receipt: WriteReceipt?, activation: ActivationRequirement) {
        try policy.validate()
        let url = try configurationProfileURL(for: .sharedDeviceConfiguration)
        let currentState = try executor.readSnapshot(at: url)
        var dict = try decodePlistDictionary(from: currentState.data, url: url)
        let currentEntry = try OriginalPlistEntry(rawValue: dict[LockScreenFootnotePolicy.key])
        let desiredEntry: OriginalPlistEntry = try policy.text.map { .present(try PlistTypedValue(rawValue: $0)) } ?? .absent

        guard currentEntry != desiredEntry else {
            return (nil, .immediate)
        }

        var ledger = try loadProfileLedger()
        if ledger.originals[LockScreenFootnotePolicy.key] == nil {
            ledger.originals[LockScreenFootnotePolicy.key] = currentEntry
        }
        if ledger.fileExisted[ConfigurationProfileTarget.sharedDeviceConfiguration.rawValue] == nil {
            ledger.fileExisted[ConfigurationProfileTarget.sharedDeviceConfiguration.rawValue] = currentState.snapshot.existed
        }
        try saveProfileLedger(ledger)

        dict[LockScreenFootnotePolicy.key] = try desiredEntry.decodeRaw()
        let shouldDelete = dict.isEmpty && ledger.fileExisted[ConfigurationProfileTarget.sharedDeviceConfiguration.rawValue] == false
        let outputData = shouldDelete ? nil : try encodeValidatedBinaryPlist(dict, fileName: ConfigurationProfileTarget.sharedDeviceConfiguration.fileName)

        let request = AuthorizedWriteRequest(
            asset: asset(for: .sharedDeviceConfiguration, url: url),
            targetURL: url,
            targetData: outputData,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: "Update LockScreenFootnote"
        )
        let receipt = try await executor.commit(request)
        return (receipt, ConfigurationProfileTarget.sharedDeviceConfiguration.activation)
    }

    public func restoreLockScreenFootnote() async throws -> (receipt: WriteReceipt?, activation: ActivationRequirement) {
        let ledger = try loadProfileLedger()
        guard let original = ledger.originals[LockScreenFootnotePolicy.key] else {
            throw SystemTweaksError.missingOriginalBaseline("No original LockScreenFootnote baseline recorded.")
        }
        let url = try configurationProfileURL(for: .sharedDeviceConfiguration)
        let currentState = try executor.readSnapshot(at: url)
        var dict = try decodePlistDictionary(from: currentState.data, url: url)
        let currentEntry = try OriginalPlistEntry(rawValue: dict[LockScreenFootnotePolicy.key])
        if currentEntry == original {
            return (nil, .immediate)
        }
        dict[LockScreenFootnotePolicy.key] = try original.decodeRaw()
        let shouldDelete = dict.isEmpty && ledger.fileExisted[ConfigurationProfileTarget.sharedDeviceConfiguration.rawValue] == false
        let outputData = shouldDelete ? nil : try encodeValidatedBinaryPlist(dict, fileName: ConfigurationProfileTarget.sharedDeviceConfiguration.fileName)

        let request = AuthorizedWriteRequest(
            asset: asset(for: .sharedDeviceConfiguration, url: url),
            targetURL: url,
            targetData: outputData,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: "Restore original LockScreenFootnote"
        )
        let receipt = try await executor.commit(request)
        return (receipt, ConfigurationProfileTarget.sharedDeviceConfiguration.activation)
    }

    public func loadSupervisedPolicy() async throws -> SupervisedPolicy {
        let url = try configurationProfileURL(for: .cloudConfigurationDetails)
        let dict = try readRawDictionary(at: url)
        let enabled = (dict[SupervisedPolicy.key] as? NSNumber).map {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : ($0.intValue != 0)
        } ?? false
        return SupervisedPolicy(enabled: enabled)
    }

    /// Enabling writes `IsSupervised = true`; disabling removes the `IsSupervised` key (never writes `false`).
    public func applySupervisedPolicy(_ policy: SupervisedPolicy) async throws -> (receipt: WriteReceipt?, activation: ActivationRequirement) {
        let url = try configurationProfileURL(for: .cloudConfigurationDetails)
        let currentState = try executor.readSnapshot(at: url)
        var dict = try decodePlistDictionary(from: currentState.data, url: url)
        let currentEntry = try OriginalPlistEntry(rawValue: dict[SupervisedPolicy.key])

        var ledger = try loadProfileLedger()
        if ledger.originals[SupervisedPolicy.key] == nil {
            ledger.originals[SupervisedPolicy.key] = currentEntry
        }
        if ledger.fileExisted[ConfigurationProfileTarget.cloudConfigurationDetails.rawValue] == nil {
            ledger.fileExisted[ConfigurationProfileTarget.cloudConfigurationDetails.rawValue] = currentState.snapshot.existed
        }
        try saveProfileLedger(ledger)

        if policy.enabled {
            dict[SupervisedPolicy.key] = NSNumber(value: true)
        } else {
            dict.removeValue(forKey: SupervisedPolicy.key)
        }

        let outputData = try encodeValidatedBinaryPlist(dict, fileName: ConfigurationProfileTarget.cloudConfigurationDetails.fileName)
        let request = AuthorizedWriteRequest(
            asset: asset(for: .cloudConfigurationDetails, url: url),
            targetURL: url,
            targetData: outputData,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: policy.enabled ? "Enable IsSupervised" : "Remove IsSupervised"
        )
        let receipt = try await executor.commit(request)
        return (receipt, ConfigurationProfileTarget.cloudConfigurationDetails.activation)
    }

    // MARK: - Per-Key Original Snapshot Persistence

    private func loadOriginalSnapshot(for domain: PreferenceDomain) throws -> [String: OriginalPlistEntry] {
        let url = snapshotURL(for: domain)
        guard FileManager().fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: [Any]],
              !raw.isEmpty,
              raw.values.allSatisfy({ $0.count <= 1 }) else {
            throw SystemTweaksError.missingOriginalBaseline("Corrupt original preference snapshot for \(domain.rawValue).")
        }
        var result: [String: OriginalPlistEntry] = [:]
        for (key, box) in raw {
            if let value = box.first {
                result[key] = .present(try PlistTypedValue(rawValue: value))
            } else {
                result[key] = .absent
            }
        }
        return result
    }

    private func recordOriginals(
        domain: PreferenceDomain,
        keys: [String],
        currentDictionary: [String: Any]
    ) throws {
        var saved = try loadOriginalSnapshot(for: domain)
        var changed = false
        for key in keys where saved[key] == nil {
            saved[key] = try OriginalPlistEntry(rawValue: currentDictionary[key])
            changed = true
        }
        guard changed, !saved.isEmpty else { return }

        // Encode using Facet's exact representation: empty array `[]` for absent key,
        // single-element array `[value]` preserving exact plist type (including `false`).
        var encodedMap: [String: [Any]] = [:]
        for (key, entry) in saved {
            switch entry {
            case .absent:
                encodedMap[key] = []
            case .present(let value):
                encodedMap[key] = [try value.decodeRaw()]
            }
        }
        let bytes = try PropertyListSerialization.data(fromPropertyList: encodedMap, format: .binary, options: 0)
        let url = snapshotURL(for: domain)
        try FileManager().createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFileIO.writeAtomically(bytes, to: url)
        guard (try? Data(contentsOf: url)) == bytes else {
            throw SystemTweaksError.backupVerificationFailed("Preference original snapshot verification failed for \(domain.rawValue).")
        }
    }

    private func loadProfileLedger() throws -> ProfileLedger {
        let url = profileLedgerURL()
        guard FileManager().fileExists(atPath: url.path) else {
            return ProfileLedger(version: 1, originals: [:], fileExisted: [:])
        }
        let data = try Data(contentsOf: url)
        let decoded = try PropertyListDecoder().decode(ProfileLedger.self, from: data)
        guard decoded.version == 1 else {
            throw SystemTweaksError.missingOriginalBaseline("Unsupported configuration profile ledger version.")
        }
        return decoded
    }

    private func saveProfileLedger(_ ledger: ProfileLedger) throws {
        let url = profileLedgerURL()
        try FileManager().createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListEncoder().encode(ledger)
        try AtomicFileIO.writeAtomically(data, to: url)
        guard (try? Data(contentsOf: url)) == data else {
            throw SystemTweaksError.backupVerificationFailed("Configuration profile ledger verification failed.")
        }
    }

    // MARK: - Plist Helpers

    private func readRawDictionary(at url: URL) throws -> [String: Any] {
        let state = try executor.readSnapshot(at: url)
        return try decodePlistDictionary(from: state.data, url: url)
    }

    private func decodePlistDictionary(from data: Data?, url: URL) throws -> [String: Any] {
        guard let data else { return [:] }
        return try Self.parseDictionary(data, fileName: url.lastPathComponent)
    }

    private static func parseDictionary(_ data: Data, fileName: String) throws -> [String: Any] {
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw SystemTweaksError.invalidPlist("\(fileName) root is not a dictionary.")
        }
        return dict
    }

    private func encodeValidatedBinaryPlist(_ dictionary: [String: Any], fileName: String) throws -> Data {
        guard PropertyListSerialization.propertyList(dictionary, isValidFor: .binary) else {
            throw SystemTweaksError.invalidPlist("Dictionary for \(fileName) cannot be encoded as binary plist.")
        }
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        guard data.starts(with: Data("bplist00".utf8)) else {
            throw SystemTweaksError.invalidPlist("Encoded plist for \(fileName) missing bplist00 header.")
        }
        _ = try Self.parseDictionary(data, fileName: fileName)
        return data
    }
}
