// SPDX-License-Identifier: GPL-3.0-only
// Derived in part from Facet (PortableSettings.swift, SettingsTransfer.swift).
import CryptoKit
import Foundation

public struct DecodedConfigDocument: Sendable, Hashable {
    public let sourceTool: UpstreamToolSource
    public let schemaVersion: Int
    public let accessMode: ConfigStoreAccessMode
    public let statusBar: PortableStatusBarConfig?
    public let statusBarPresence: [String: KeyPresence]
    public let statusPresets: [PortableStatusPreset]?
    public let toolRecords: [UpstreamToolSource: ToolConfigRecord]
    public let unknownTopLevelFields: [String: ConfigJSONValue]
    public let excludedSensitiveKeys: [String]
    public let compatibleKeys: [String]
    public let ignoredKeys: [String]
    public let payloadSHA256: String

    public init(
        sourceTool: UpstreamToolSource,
        schemaVersion: Int,
        accessMode: ConfigStoreAccessMode,
        statusBar: PortableStatusBarConfig?,
        statusBarPresence: [String: KeyPresence],
        statusPresets: [PortableStatusPreset]?,
        toolRecords: [UpstreamToolSource: ToolConfigRecord],
        unknownTopLevelFields: [String: ConfigJSONValue],
        excludedSensitiveKeys: [String],
        compatibleKeys: [String],
        ignoredKeys: [String],
        payloadSHA256: String
    ) {
        self.sourceTool = sourceTool
        self.schemaVersion = schemaVersion
        self.accessMode = accessMode
        self.statusBar = statusBar
        self.statusBarPresence = statusBarPresence
        self.statusPresets = statusPresets
        self.toolRecords = toolRecords
        self.unknownTopLevelFields = unknownTopLevelFields
        self.excludedSensitiveKeys = excludedSensitiveKeys.sorted()
        self.compatibleKeys = compatibleKeys.sorted()
        self.ignoredKeys = ignoredKeys.sorted()
        self.payloadSHA256 = payloadSHA256
    }
}

/// Wire format for Osmium's portable, re-importable versioned configuration bundle.
public struct OsmiumPortableBundleWire: Codable, Sendable, Hashable {
    public static let formatIdentifier = "osmium-config-bundle"

    public let format: String
    public let schemaVersion: Int
    public let sourceTool: UpstreamToolSource
    public let exportedAt: Date
    public let statusBar: PortableStatusBarConfig
    public let statusBarPresence: [String: KeyPresence]
    public let statusPresets: [PortableStatusPreset]
    public let toolConfigs: [UpstreamToolSource: ToolConfigRecord]
    public let unknownTopLevelFields: [String: ConfigJSONValue]

    public init(
        format: String = OsmiumPortableBundleWire.formatIdentifier,
        schemaVersion: Int = OsmiumConfigState.currentSchemaVersion,
        sourceTool: UpstreamToolSource = .osmium,
        exportedAt: Date = Date(),
        statusBar: PortableStatusBarConfig,
        statusBarPresence: [String: KeyPresence],
        statusPresets: [PortableStatusPreset],
        toolConfigs: [UpstreamToolSource: ToolConfigRecord],
        unknownTopLevelFields: [String: ConfigJSONValue]
    ) {
        self.format = format
        self.schemaVersion = schemaVersion
        self.sourceTool = sourceTool
        self.exportedAt = exportedAt
        self.statusBar = statusBar
        self.statusBarPresence = statusBarPresence
        self.statusPresets = statusPresets
        self.toolConfigs = toolConfigs
        self.unknownTopLevelFields = unknownTopLevelFields
    }
}

public enum ConfigBundleCodec {
    public static let maxByteLimit = UpstreamToolSchemaCatalog.maxByteLimit
    public static let maxSupportedSchemaVersion = OsmiumConfigState.currentSchemaVersion

    /// Decodes a versioned configuration payload from Osmium, Facet (`PortableSettings` v1),
    /// WQ Files, GestaltX, Regitela, or FilzaWorse.
    ///
    /// Preserves source tool attribution, exact JSON value types, missing-key vs explicit-`false`
    /// distinctions, and unknown fields; strips non-portable sensitive keys; and opens future
    /// schema versions in read-only mode without throwing during inspection.
    public static func decode(
        _ data: Data,
        sourceHint: UpstreamToolSource? = nil,
        options: ConfigImportOptions = ConfigImportOptions()
    ) throws -> DecodedConfigDocument {
        guard data.count <= maxByteLimit else {
            throw ConfigMigrationError.payloadTooLarge(bytes: data.count, limit: maxByteLimit)
        }
        guard !data.isEmpty else {
            throw ConfigMigrationError.invalidJSON("Empty payload.")
        }

        let payloadSHA256 = sha256Hex(data)
        let rootValue: ConfigJSONValue
        do {
            rootValue = try makeDecoder().decode(ConfigJSONValue.self, from: data)
        } catch {
            throw ConfigMigrationError.invalidJSON(error.localizedDescription)
        }

        guard case .object(let root) = rootValue else {
            throw ConfigMigrationError.rootNotObject
        }

        // 1. Detect Osmium portable bundle v1+
        if case .string(let format) = root["format"], format == OsmiumPortableBundleWire.formatIdentifier {
            return try decodeOsmiumBundle(
                data: data,
                root: root,
                payloadSHA256: payloadSHA256,
                options: options
            )
        }

        // 2. Detect Facet PortableSettings (`version` + `status` + `presets` + `preferences`)
        if isFacetPortablePayload(root: root, sourceHint: sourceHint) {
            return try decodeFacetPortable(
                root: root,
                payloadSHA256: payloadSHA256,
                options: options
            )
        }

        // 3. Generic versioned upstream tool envelope or raw key-value export
        return try decodeUpstreamToolPayload(
            root: root,
            sourceHint: sourceHint,
            payloadSHA256: payloadSHA256,
            options: options
        )
    }

    /// Exports a verified, re-importable configuration package.
    public static func export(
        state: OsmiumConfigState,
        format: ConfigExportFormat,
        options: ConfigExportOptions = ConfigExportOptions()
    ) throws -> ConfigExportPackage {
        guard state.schemaVersion <= maxSupportedSchemaVersion else {
            throw ConfigMigrationError.futureSchemaReadOnly(
                foundVersion: state.schemaVersion,
                maxSupportedVersion: maxSupportedSchemaVersion
            )
        }

        switch format {
        case .osmiumBundleV1:
            return try exportOsmiumBundleV1(state: state, options: options)
        case .facetPortableV1:
            return try exportFacetPortableV1(state: state, options: options)
        }
    }

    // MARK: - Osmium Bundle v1+

    private static func decodeOsmiumBundle(
        data: Data,
        root: [String: ConfigJSONValue],
        payloadSHA256: String,
        options: ConfigImportOptions
    ) throws -> DecodedConfigDocument {
        let schemaVersion = try extractSchemaVersion(from: root, keys: ["schemaVersion", "version"], defaultValue: nil)
        guard schemaVersion >= 1 else {
            throw ConfigMigrationError.unsupportedVersion(schemaVersion)
        }

        let knownBundleKeys: Set<String> = [
            "format", "schemaVersion", "sourceTool", "exportedAt",
            "statusBar", "statusBarPresence", "statusPresets",
            "toolConfigs", "unknownTopLevelFields"
        ]

        var unknownTopLevel = extractUnknownTopLevel(from: root, knownKeys: knownBundleKeys)
        if case .object(let explicitUnknowns) = root["unknownTopLevelFields"] {
            for (key, value) in explicitUnknowns {
                unknownTopLevel[key] = value
            }
        }

        if schemaVersion > maxSupportedSchemaVersion {
            return DecodedConfigDocument(
                sourceTool: .osmium,
                schemaVersion: schemaVersion,
                accessMode: .readOnlyFutureVersion(
                    foundVersion: schemaVersion,
                    maxSupportedVersion: maxSupportedSchemaVersion
                ),
                statusBar: nil,
                statusBarPresence: [:],
                statusPresets: nil,
                toolRecords: [:],
                unknownTopLevelFields: unknownTopLevel,
                excludedSensitiveKeys: [],
                compatibleKeys: [],
                ignoredKeys: [],
                payloadSHA256: payloadSHA256
            )
        }

        let wire: OsmiumPortableBundleWire
        do {
            wire = try makeDecoder().decode(OsmiumPortableBundleWire.self, from: data)
        } catch {
            throw ConfigMigrationError.invalidJSON("Invalid Osmium bundle: \(error.localizedDescription)")
        }

        let validatedStatus = try wire.statusBar.validated(archive: options.supportsStatusBarArchive)
        let validatedPresets = try PortableStatusPreset.validated(
            wire.statusPresets,
            archive: options.supportsStatusBarArchive
        )

        var sanitizedToolRecords: [UpstreamToolSource: ToolConfigRecord] = [:]
        var excludedSensitive: Set<String> = []
        var compatibleKeys: Set<String> = []
        var ignoredKeys: Set<String> = []

        for (tool, record) in wire.toolConfigs {
            var keptEntries: [String: TypedConfigEntry] = [:]
            var keptUnknowns: [String: ConfigJSONValue] = [:]

            for (key, entry) in record.entries {
                if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                    excludedSensitive.insert(key)
                    continue
                }
                if tool == .facet, let allowed = options.allowedFacetPreferenceKeys, !allowed.contains(key) {
                    ignoredKeys.insert(key)
                } else {
                    compatibleKeys.insert(key)
                }
                keptEntries[key] = entry
            }

            for (key, value) in record.unknownFields {
                if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                    excludedSensitive.insert(key)
                    continue
                }
                keptUnknowns[key] = value
            }

            sanitizedToolRecords[tool] = ToolConfigRecord(
                sourceTool: tool,
                sourceSchemaVersion: record.sourceSchemaVersion,
                entries: keptEntries,
                missingKnownKeys: record.missingKnownKeys,
                unknownFields: keptUnknowns,
                lastMigratedAt: record.lastMigratedAt
            )
        }

        var filteredTopUnknowns: [String: ConfigJSONValue] = [:]
        for (key, value) in unknownTopLevel {
            if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                excludedSensitive.insert(key)
            } else {
                filteredTopUnknowns[key] = value
            }
        }

        return DecodedConfigDocument(
            sourceTool: wire.sourceTool,
            schemaVersion: wire.schemaVersion,
            accessMode: .readWrite,
            statusBar: validatedStatus,
            statusBarPresence: wire.statusBarPresence,
            statusPresets: validatedPresets,
            toolRecords: sanitizedToolRecords,
            unknownTopLevelFields: filteredTopUnknowns,
            excludedSensitiveKeys: Array(excludedSensitive),
            compatibleKeys: Array(compatibleKeys),
            ignoredKeys: Array(ignoredKeys),
            payloadSHA256: payloadSHA256
        )
    }

    // MARK: - Facet PortableSettings v1+

    private static func isFacetPortablePayload(
        root: [String: ConfigJSONValue],
        sourceHint: UpstreamToolSource?
    ) -> Bool {
        if root["version"] != nil && root["status"] != nil && root["presets"] != nil && root["preferences"] != nil {
            return true
        }
        if sourceHint == .facet && (root["status"] != nil || root["presets"] != nil) {
            return true
        }
        return false
    }

    private static func decodeFacetPortable(
        root: [String: ConfigJSONValue],
        payloadSHA256: String,
        options: ConfigImportOptions
    ) throws -> DecodedConfigDocument {
        let version = try extractSchemaVersion(from: root, keys: ["version", "schemaVersion"], defaultValue: nil)
        guard version >= 1 else {
            throw ConfigMigrationError.unsupportedVersion(version)
        }

        let knownTopKeys: Set<String> = ["version", "schemaVersion", "source", "status", "presets", "preferences"]
        var topUnknowns: [String: ConfigJSONValue] = [:]
        var excludedSensitive: Set<String> = []

        for (key, value) in root where !knownTopKeys.contains(key) {
            if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                excludedSensitive.insert(key)
            } else {
                topUnknowns[key] = value
            }
        }

        if version > maxSupportedSchemaVersion {
            return DecodedConfigDocument(
                sourceTool: .facet,
                schemaVersion: version,
                accessMode: .readOnlyFutureVersion(
                    foundVersion: version,
                    maxSupportedVersion: maxSupportedSchemaVersion
                ),
                statusBar: nil,
                statusBarPresence: [:],
                statusPresets: nil,
                toolRecords: [:],
                unknownTopLevelFields: topUnknowns,
                excludedSensitiveKeys: Array(excludedSensitive),
                compatibleKeys: [],
                ignoredKeys: [],
                payloadSHA256: payloadSHA256
            )
        }

        // Decode & validate status
        guard let statusVal = root["status"], case .object(let statusObj) = statusVal else {
            throw ConfigMigrationError.invalidField(path: "status", reason: "Must be a JSON object.")
        }
        let statusData = try makeEncoder().encode(statusVal)
        let decodedStatus: PortableStatusBarConfig
        do {
            decodedStatus = try makeDecoder().decode(PortableStatusBarConfig.self, from: statusData)
        } catch {
            throw ConfigMigrationError.invalidField(path: "status", reason: error.localizedDescription)
        }
        let validatedStatus = try decodedStatus.validated(archive: options.supportsStatusBarArchive)

        // Track explicit presence vs missing keys inside status, plus unknown status keys
        var statusPresence: [String: KeyPresence] = [:]
        for key in PortableStatusBarConfig.allKnownKeys {
            statusPresence[key] = statusObj[key] != nil ? .present : .missing
        }
        var unknownStatusFields: [String: ConfigJSONValue] = [:]
        for (key, value) in statusObj where !PortableStatusBarConfig.allKnownKeys.contains(key) {
            if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                excludedSensitive.insert("status.\(key)")
            } else {
                unknownStatusFields[key] = value
            }
        }

        // Decode & validate presets
        guard let presetsVal = root["presets"], case .array = presetsVal else {
            throw ConfigMigrationError.invalidField(path: "presets", reason: "Must be a JSON array.")
        }
        let presetsData = try makeEncoder().encode(presetsVal)
        let decodedPresets: [PortableStatusPreset]
        do {
            decodedPresets = try makeDecoder().decode([PortableStatusPreset].self, from: presetsData)
        } catch {
            throw ConfigMigrationError.invalidField(path: "presets", reason: error.localizedDescription)
        }
        let validatedPresets = try PortableStatusPreset.validated(
            decodedPresets,
            archive: options.supportsStatusBarArchive
        )

        // Decode preferences preserving explicit false vs missing, exact value types, and unknown keys
        guard let prefsVal = root["preferences"], case .object(let prefsObj) = prefsVal else {
            throw ConfigMigrationError.invalidField(path: "preferences", reason: "Must be a JSON object.")
        }

        let knownFacetKeys = UpstreamToolSchemaCatalog.facetKnownPreferences
        var entries: [String: TypedConfigEntry] = [:]
        var unknownPrefFields: [String: ConfigJSONValue] = [:]
        var compatibleKeys: [String] = []
        var ignoredKeys: [String] = []

        for (key, value) in prefsObj {
            if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                excludedSensitive.insert(key)
                continue
            }

            let isKnown = knownFacetKeys.contains(key)
            if isKnown {
                let allowed = options.allowedFacetPreferenceKeys?.contains(key) ?? true
                if allowed {
                    compatibleKeys.append(key)
                } else {
                    ignoredKeys.append(key)
                }
                entries[key] = TypedConfigEntry.present(
                    key: key,
                    sourceTool: .facet,
                    domain: "preferences",
                    value: value,
                    isKnown: true
                )
            } else {
                ignoredKeys.append(key)
                unknownPrefFields[key] = value
                entries[key] = TypedConfigEntry.present(
                    key: key,
                    sourceTool: .facet,
                    domain: "preferences",
                    value: value,
                    isKnown: false
                )
            }
        }

        let missingKnownKeys = knownFacetKeys.filter { prefsObj[$0] == nil }.sorted()
        var mergedUnknowns = unknownPrefFields
        if !unknownStatusFields.isEmpty {
            mergedUnknowns["__status_unknown__"] = .object(unknownStatusFields)
        }

        let toolRecord = ToolConfigRecord(
            sourceTool: .facet,
            sourceSchemaVersion: version,
            entries: entries,
            missingKnownKeys: missingKnownKeys,
            unknownFields: mergedUnknowns
        )

        return DecodedConfigDocument(
            sourceTool: .facet,
            schemaVersion: version,
            accessMode: .readWrite,
            statusBar: validatedStatus,
            statusBarPresence: statusPresence,
            statusPresets: validatedPresets,
            toolRecords: [.facet: toolRecord],
            unknownTopLevelFields: topUnknowns,
            excludedSensitiveKeys: Array(excludedSensitive),
            compatibleKeys: compatibleKeys,
            ignoredKeys: ignoredKeys,
            payloadSHA256: payloadSHA256
        )
    }

    // MARK: - Upstream Tool Versioned Payload (WQ Files, GestaltX, Regitela, FilzaWorse, or Facet Envelope)

    private static func decodeUpstreamToolPayload(
        root: [String: ConfigJSONValue],
        sourceHint: UpstreamToolSource?,
        payloadSHA256: String,
        options: ConfigImportOptions
    ) throws -> DecodedConfigDocument {
        let resolvedSource = try resolveSourceTool(root: root, hint: sourceHint)
        let schemaVersion = try extractSchemaVersion(
            from: root,
            keys: ["schemaVersion", "version"],
            defaultValue: 1
        )
        guard schemaVersion >= 1 else {
            throw ConfigMigrationError.unsupportedVersion(schemaVersion)
        }

        let envelopeMetaKeys: Set<String> = [
            "source", "sourceTool", "schemaVersion", "version",
            "preferences", "settings", "domains", "entries", "metadata"
        ]
        var topUnknowns: [String: ConfigJSONValue] = [:]
        var excludedSensitive: Set<String> = []

        if schemaVersion > maxSupportedSchemaVersion {
            for (key, value) in root where !envelopeMetaKeys.contains(key) {
                if !UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                    topUnknowns[key] = value
                }
            }
            return DecodedConfigDocument(
                sourceTool: resolvedSource,
                schemaVersion: schemaVersion,
                accessMode: .readOnlyFutureVersion(
                    foundVersion: schemaVersion,
                    maxSupportedVersion: maxSupportedSchemaVersion
                ),
                statusBar: nil,
                statusBarPresence: [:],
                statusPresets: nil,
                toolRecords: [:],
                unknownTopLevelFields: topUnknowns,
                excludedSensitiveKeys: [],
                compatibleKeys: [],
                ignoredKeys: [],
                payloadSHA256: payloadSHA256
            )
        }

        // Determine whether this is an explicit envelope (`preferences`/`settings`/`domains`) or a flat key-value map.
        let payloadPairs: [(domain: String?, key: String, value: ConfigJSONValue)]
        let hasStructuredContainer = root["preferences"] != nil || root["settings"] != nil || root["domains"] != nil

        if hasStructuredContainer {
            var collected: [(String?, String, ConfigJSONValue)] = []

            if let prefs = root["preferences"] {
                guard case .object(let dict) = prefs else {
                    throw ConfigMigrationError.invalidField(path: "preferences", reason: "Must be a JSON object.")
                }
                for (k, v) in dict { collected.append(("preferences", k, v)) }
            }
            if let settings = root["settings"] {
                guard case .object(let dict) = settings else {
                    throw ConfigMigrationError.invalidField(path: "settings", reason: "Must be a JSON object.")
                }
                for (k, v) in dict { collected.append(("settings", k, v)) }
            }
            if let domains = root["domains"] {
                guard case .object(let domainDict) = domains else {
                    throw ConfigMigrationError.invalidField(path: "domains", reason: "Must be a JSON object.")
                }
                for (domainName, domainVal) in domainDict {
                    guard case .object(let kv) = domainVal else {
                        throw ConfigMigrationError.invalidField(
                            path: "domains.\(domainName)",
                            reason: "Domain payload must be a JSON object."
                        )
                    }
                    for (k, v) in kv { collected.append((domainName, k, v)) }
                }
            }

            for (k, v) in root where !envelopeMetaKeys.contains(k) {
                if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(k) {
                    excludedSensitive.insert(k)
                } else {
                    topUnknowns[k] = v
                }
            }
            payloadPairs = collected
        } else {
            let flatMetaKeys: Set<String> = ["source", "sourceTool", "schemaVersion", "version"]
            payloadPairs = root.compactMap { key, value in
                flatMetaKeys.contains(key) ? nil : (nil, key, value)
            }
        }

        let knownKeys = UpstreamToolSchemaCatalog.knownKeys(for: resolvedSource)
        var entries: [String: TypedConfigEntry] = [:]
        var unknownFields: [String: ConfigJSONValue] = [:]
        var compatibleKeys: [String] = []
        var ignoredKeys: [String] = []

        for (domain, key, value) in payloadPairs {
            if UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) {
                excludedSensitive.insert(key)
                continue
            }
            let isKnown = knownKeys.contains(key)
            let storageKey = domain.flatMap { $0 == "preferences" || $0 == "settings" ? nil : "\($0)::\(key)" } ?? key
            entries[storageKey] = TypedConfigEntry.present(
                key: storageKey,
                originalKey: key,
                sourceTool: resolvedSource,
                domain: domain,
                value: value,
                isKnown: isKnown
            )
            if isKnown {
                compatibleKeys.append(storageKey)
            } else {
                ignoredKeys.append(storageKey)
                unknownFields[storageKey] = value
            }
        }

        let presentOriginalKeys = Set(entries.values.map(\.originalKey))
        let missingKnownKeys = knownKeys.filter { !presentOriginalKeys.contains($0) }.sorted()

        let record = ToolConfigRecord(
            sourceTool: resolvedSource,
            sourceSchemaVersion: schemaVersion,
            entries: entries,
            missingKnownKeys: missingKnownKeys,
            unknownFields: unknownFields
        )

        return DecodedConfigDocument(
            sourceTool: resolvedSource,
            schemaVersion: schemaVersion,
            accessMode: .readWrite,
            statusBar: nil,
            statusBarPresence: [:],
            statusPresets: nil,
            toolRecords: [resolvedSource: record],
            unknownTopLevelFields: topUnknowns,
            excludedSensitiveKeys: Array(excludedSensitive),
            compatibleKeys: compatibleKeys,
            ignoredKeys: ignoredKeys,
            payloadSHA256: payloadSHA256
        )
    }

    // MARK: - Export

    private static func exportOsmiumBundleV1(
        state: OsmiumConfigState,
        options: ConfigExportOptions
    ) throws -> ConfigExportPackage {
        let validatedStatus = try state.statusBar.validated(archive: options.supportsStatusBarArchive)
        let validatedPresets = try PortableStatusPreset.validated(
            state.statusPresets,
            archive: options.supportsStatusBarArchive
        )

        var sanitizedTools: [UpstreamToolSource: ToolConfigRecord] = [:]
        var entryCount = 0
        for (tool, record) in state.toolConfigs {
            let cleanEntries = record.entries.filter {
                !UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey($0.key)
            }
            let cleanUnknowns = record.unknownFields.filter {
                !UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey($0.key)
            }
            entryCount += cleanEntries.count
            sanitizedTools[tool] = ToolConfigRecord(
                sourceTool: tool,
                sourceSchemaVersion: record.sourceSchemaVersion,
                entries: cleanEntries,
                missingKnownKeys: record.missingKnownKeys,
                unknownFields: cleanUnknowns,
                lastMigratedAt: record.lastMigratedAt
            )
        }

        let cleanTopUnknowns = state.unknownTopLevelFields.filter {
            !UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey($0.key)
        }

        let wire = OsmiumPortableBundleWire(
            schemaVersion: OsmiumConfigState.currentSchemaVersion,
            sourceTool: .osmium,
            exportedAt: state.updatedAt,
            statusBar: validatedStatus,
            statusBarPresence: state.statusBarPresence,
            statusPresets: validatedPresets,
            toolConfigs: sanitizedTools,
            unknownTopLevelFields: cleanTopUnknowns
        )

        let data = try makeEncoder().encode(wire)
        guard data.count <= maxByteLimit else {
            throw ConfigMigrationError.payloadTooLarge(bytes: data.count, limit: maxByteLimit)
        }

        // Self-verify round-trip decode before handing back export package
        _ = try decode(
            data,
            sourceHint: .osmium,
            options: ConfigImportOptions(
                supportsStatusBarArchive: options.supportsStatusBarArchive,
                allowedFacetPreferenceKeys: options.allowedFacetPreferenceKeys
            )
        )

        return ConfigExportPackage(
            format: .osmiumBundleV1,
            schemaVersion: OsmiumConfigState.currentSchemaVersion,
            data: data,
            sha256: sha256Hex(data),
            entryCount: entryCount
        )
    }

    private static func exportFacetPortableV1(
        state: OsmiumConfigState,
        options: ConfigExportOptions
    ) throws -> ConfigExportPackage {
        let validatedStatus = try state.statusBar.validated(archive: options.supportsStatusBarArchive)
        let validatedPresets = try PortableStatusPreset.validated(
            state.statusPresets,
            archive: options.supportsStatusBarArchive
        )

        var boolPrefs: [String: Bool] = [:]
        if let facetRecord = state.toolConfigs[.facet] {
            for (key, entry) in facetRecord.entries where entry.presence == .present {
                guard !UpstreamToolSchemaCatalog.isSensitiveOrNonPortableKey(key) else { continue }
                if let allowed = options.allowedFacetPreferenceKeys, !allowed.contains(key) {
                    continue
                }
                if case .bool(let flag) = entry.value {
                    boolPrefs[key] = flag
                }
            }
        }

        let wire = FacetPortableSettingsWire(
            version: 1,
            status: validatedStatus,
            presets: validatedPresets,
            preferences: boolPrefs
        )

        let data = try makeEncoder().encode(wire)
        guard data.count <= maxByteLimit else {
            throw ConfigMigrationError.payloadTooLarge(bytes: data.count, limit: maxByteLimit)
        }

        // Mirrors Facet's SettingsTransfer.exportDraft() self-decode check
        _ = try decode(
            data,
            sourceHint: .facet,
            options: ConfigImportOptions(
                supportsStatusBarArchive: options.supportsStatusBarArchive,
                allowedFacetPreferenceKeys: options.allowedFacetPreferenceKeys
            )
        )

        return ConfigExportPackage(
            format: .facetPortableV1,
            schemaVersion: 1,
            data: data,
            sha256: sha256Hex(data),
            entryCount: boolPrefs.count
        )
    }

    // MARK: - Helpers

    private static func extractSchemaVersion(
        from root: [String: ConfigJSONValue],
        keys: [String],
        defaultValue: Int?
    ) throws -> Int {
        for key in keys {
            if let value = root[key] {
                guard case .integer(let raw) = value, let version = Int(exactly: raw) else {
                    throw ConfigMigrationError.invalidField(path: key, reason: "Schema version must be an integer.")
                }
                return version
            }
        }
        if let defaultValue {
            return defaultValue
        }
        throw ConfigMigrationError.invalidField(path: keys.first ?? "schemaVersion", reason: "Missing schema version.")
    }

    private static func extractUnknownTopLevel(
        from root: [String: ConfigJSONValue],
        knownKeys: Set<String>
    ) -> [String: ConfigJSONValue] {
        var unknowns: [String: ConfigJSONValue] = [:]
        for (key, value) in root where !knownKeys.contains(key) {
            unknowns[key] = value
        }
        return unknowns
    }

    private static func resolveSourceTool(
        root: [String: ConfigJSONValue],
        hint: UpstreamToolSource?
    ) throws -> UpstreamToolSource {
        for metaKey in ["sourceTool", "source"] {
            if case .string(let raw) = root[metaKey] {
                if let parsed = UpstreamToolSource(rawValue: raw.lowercased()) {
                    return parsed
                }
                switch raw.lowercased() {
                case "wqfiles", "wq-files", "wq files":
                    return .wqFiles
                case "filzaworse", "filza-worse", "filza worse":
                    return .filzaWorse
                case "gestalt-x":
                    return .gestaltX
                default:
                    throw ConfigMigrationError.invalidField(path: metaKey, reason: "Unknown source tool: \(raw)")
                }
            }
        }

        if let hint {
            return hint
        }

        // Infer from well-known upstream key prefixes
        let keys = Set(root.keys)
        if keys.contains(where: { $0.hasPrefix("WQ") }) { return .wqFiles }
        if keys.contains(where: { $0.hasPrefix("GestaltX.") }) { return .gestaltX }
        if keys.contains(where: { UpstreamToolSchemaCatalog.regitelaKnownPreferences.contains($0) }) { return .regitela }
        if keys.contains(where: { $0.hasPrefix("Filza") }) { return .filzaWorse }
        if keys.contains(where: { UpstreamToolSchemaCatalog.facetKnownPreferences.contains($0) }) { return .facet }
        return .osmium
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
