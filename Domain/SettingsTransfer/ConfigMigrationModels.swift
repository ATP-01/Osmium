// SPDX-License-Identifier: GPL-3.0-only
// Derived in part from Facet (PortableSettings.swift, SettingsTransfer.swift, StatusBarStore.swift).
import CryptoKit
import Foundation

public enum UpstreamToolSource: String, Codable, CodingKeyRepresentable, Sendable, Hashable, CaseIterable {
    case osmium
    case facet
    case wqFiles = "wq_files"
    case gestaltX = "gestaltx"
    case regitela
    case filzaWorse = "filza_worse"
}

public enum ConfigValueType: String, Codable, Sendable, Hashable {
    case bool
    case integer
    case double
    case string
    case array
    case object
    case null
    case absent
}

public indirect enum ConfigJSONValue: Sendable, Hashable, Codable, CustomDebugStringConvertible {
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case array([ConfigJSONValue])
    case object([String: ConfigJSONValue])
    case null

    public var valueType: ConfigValueType {
        switch self {
        case .bool: return .bool
        case .integer: return .integer
        case .double: return .double
        case .string: return .string
        case .array: return .array
        case .object: return .object
        case .null: return .null
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .integer(let value) = self { return Int(exactly: value) }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: ConfigJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var arrayValue: [ConfigJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var debugDescription: String {
        switch self {
        case .bool(let v): return v ? "true" : "false"
        case .integer(let v): return "\(v)"
        case .double(let v): return "\(v)"
        case .string(let v): return "\"\(v)\""
        case .array(let v): return "[\(v.count) items]"
        case .object(let v): return "{\(v.count) keys}"
        case .null: return "null"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let integer = try? container.decode(Int64.self) {
            self = .integer(integer)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([ConfigJSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: ConfigJSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public enum KeyPresence: String, Codable, Sendable, Hashable {
    case present
    case missing
}

public struct TypedConfigEntry: Codable, Sendable, Hashable {
    public let key: String
    public let originalKey: String
    public let sourceTool: UpstreamToolSource
    public let domain: String?
    public let presence: KeyPresence
    public let valueType: ConfigValueType
    public let value: ConfigJSONValue?
    public let isKnown: Bool

    public init(
        key: String,
        originalKey: String? = nil,
        sourceTool: UpstreamToolSource,
        domain: String? = nil,
        presence: KeyPresence,
        valueType: ConfigValueType,
        value: ConfigJSONValue?,
        isKnown: Bool
    ) {
        self.key = key
        self.originalKey = originalKey ?? key
        self.sourceTool = sourceTool
        self.domain = domain
        self.presence = presence
        self.valueType = valueType
        self.value = value
        self.isKnown = isKnown
    }

    public static func present(
        key: String,
        originalKey: String? = nil,
        sourceTool: UpstreamToolSource,
        domain: String? = nil,
        value: ConfigJSONValue,
        isKnown: Bool
    ) -> TypedConfigEntry {
        TypedConfigEntry(
            key: key,
            originalKey: originalKey,
            sourceTool: sourceTool,
            domain: domain,
            presence: .present,
            valueType: value.valueType,
            value: value,
            isKnown: isKnown
        )
    }

    public static func missing(
        key: String,
        originalKey: String? = nil,
        sourceTool: UpstreamToolSource,
        domain: String? = nil,
        isKnown: Bool = true
    ) -> TypedConfigEntry {
        TypedConfigEntry(
            key: key,
            originalKey: originalKey,
            sourceTool: sourceTool,
            domain: domain,
            presence: .missing,
            valueType: .absent,
            value: nil,
            isKnown: isKnown
        )
    }
}

/// Wire-compatible status bar override draft derived from Facet's `StatusBarConfig`.
public struct PortableStatusBarConfig: Codable, Sendable, Hashable {
    public var carrierOn: Bool
    public var carrier: String
    public var carrierBadgeOn: Bool
    public var carrierBadge: String
    public var cellularType: Int
    public var secondaryCarrierOn: Bool
    public var secondaryCarrier: String
    public var secondaryCarrierBadgeOn: Bool
    public var secondaryCarrierBadge: String
    public var timeOn: Bool
    public var time: String
    public var batteryOn: Bool
    public var battery: Int
    public var gsmOn: Bool
    public var gsmBars: Int
    public var secondaryGsmOn: Bool
    public var secondaryGsmBars: Int
    public var wifiOn: Bool
    public var wifiBars: Int
    public var breadcrumbOn: Bool
    public var breadcrumb: String
    public var hideVPN: Bool
    public var hideLocation: Bool
    public var hideRotationLock: Bool
    public var hideAlarm: Bool
    public var hideRingerSilence: Bool
    public var hideQuietMode: Bool
    public var hideBluetooth: Bool

    public static let allKnownKeys: Set<String> = [
        "carrierOn", "carrier",
        "carrierBadgeOn", "carrierBadge",
        "cellularType",
        "secondaryCarrierOn", "secondaryCarrier",
        "secondaryCarrierBadgeOn", "secondaryCarrierBadge",
        "timeOn", "time",
        "batteryOn", "battery",
        "gsmOn", "gsmBars",
        "secondaryGsmOn", "secondaryGsmBars",
        "wifiOn", "wifiBars",
        "breadcrumbOn", "breadcrumb",
        "hideVPN", "hideLocation", "hideRotationLock", "hideAlarm",
        "hideRingerSilence", "hideQuietMode", "hideBluetooth"
    ]

    public init(
        carrierOn: Bool = false,
        carrier: String = "",
        carrierBadgeOn: Bool = false,
        carrierBadge: String = "",
        cellularType: Int = 10,
        secondaryCarrierOn: Bool = false,
        secondaryCarrier: String = "",
        secondaryCarrierBadgeOn: Bool = false,
        secondaryCarrierBadge: String = "",
        timeOn: Bool = false,
        time: String = "",
        batteryOn: Bool = false,
        battery: Int = 100,
        gsmOn: Bool = false,
        gsmBars: Int = 4,
        secondaryGsmOn: Bool = false,
        secondaryGsmBars: Int = 4,
        wifiOn: Bool = false,
        wifiBars: Int = 3,
        breadcrumbOn: Bool = false,
        breadcrumb: String = "",
        hideVPN: Bool = false,
        hideLocation: Bool = false,
        hideRotationLock: Bool = false,
        hideAlarm: Bool = false,
        hideRingerSilence: Bool = false,
        hideQuietMode: Bool = false,
        hideBluetooth: Bool = false
    ) {
        self.carrierOn = carrierOn
        self.carrier = carrier
        self.carrierBadgeOn = carrierBadgeOn
        self.carrierBadge = carrierBadge
        self.cellularType = cellularType
        self.secondaryCarrierOn = secondaryCarrierOn
        self.secondaryCarrier = secondaryCarrier
        self.secondaryCarrierBadgeOn = secondaryCarrierBadgeOn
        self.secondaryCarrierBadge = secondaryCarrierBadge
        self.timeOn = timeOn
        self.time = time
        self.batteryOn = batteryOn
        self.battery = battery
        self.gsmOn = gsmOn
        self.gsmBars = gsmBars
        self.secondaryGsmOn = secondaryGsmOn
        self.secondaryGsmBars = secondaryGsmBars
        self.wifiOn = wifiOn
        self.wifiBars = wifiBars
        self.breadcrumbOn = breadcrumbOn
        self.breadcrumb = breadcrumb
        self.hideVPN = hideVPN
        self.hideLocation = hideLocation
        self.hideRotationLock = hideRotationLock
        self.hideAlarm = hideAlarm
        self.hideRingerSilence = hideRingerSilence
        self.hideQuietMode = hideQuietMode
        self.hideBluetooth = hideBluetooth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        carrierOn = try c.decodeIfPresent(Bool.self, forKey: .carrierOn) ?? false
        carrier = try c.decodeIfPresent(String.self, forKey: .carrier) ?? ""
        carrierBadgeOn = try c.decodeIfPresent(Bool.self, forKey: .carrierBadgeOn) ?? false
        carrierBadge = try c.decodeIfPresent(String.self, forKey: .carrierBadge) ?? ""
        cellularType = try c.decodeIfPresent(Int.self, forKey: .cellularType) ?? 10
        secondaryCarrierOn = try c.decodeIfPresent(Bool.self, forKey: .secondaryCarrierOn) ?? false
        secondaryCarrier = try c.decodeIfPresent(String.self, forKey: .secondaryCarrier) ?? ""
        secondaryCarrierBadgeOn = try c.decodeIfPresent(Bool.self, forKey: .secondaryCarrierBadgeOn) ?? false
        secondaryCarrierBadge = try c.decodeIfPresent(String.self, forKey: .secondaryCarrierBadge) ?? ""
        timeOn = try c.decodeIfPresent(Bool.self, forKey: .timeOn) ?? false
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? ""
        batteryOn = try c.decodeIfPresent(Bool.self, forKey: .batteryOn) ?? false
        battery = try c.decodeIfPresent(Int.self, forKey: .battery) ?? 100
        gsmOn = try c.decodeIfPresent(Bool.self, forKey: .gsmOn) ?? false
        gsmBars = try c.decodeIfPresent(Int.self, forKey: .gsmBars) ?? 4
        secondaryGsmOn = try c.decodeIfPresent(Bool.self, forKey: .secondaryGsmOn) ?? false
        secondaryGsmBars = try c.decodeIfPresent(Int.self, forKey: .secondaryGsmBars) ?? 4
        wifiOn = try c.decodeIfPresent(Bool.self, forKey: .wifiOn) ?? false
        wifiBars = try c.decodeIfPresent(Int.self, forKey: .wifiBars) ?? 3
        breadcrumbOn = try c.decodeIfPresent(Bool.self, forKey: .breadcrumbOn) ?? false
        breadcrumb = try c.decodeIfPresent(String.self, forKey: .breadcrumb) ?? ""
        hideVPN = try c.decodeIfPresent(Bool.self, forKey: .hideVPN) ?? false
        hideLocation = try c.decodeIfPresent(Bool.self, forKey: .hideLocation) ?? false
        hideRotationLock = try c.decodeIfPresent(Bool.self, forKey: .hideRotationLock) ?? false
        hideAlarm = try c.decodeIfPresent(Bool.self, forKey: .hideAlarm) ?? false
        hideRingerSilence = try c.decodeIfPresent(Bool.self, forKey: .hideRingerSilence) ?? false
        hideQuietMode = try c.decodeIfPresent(Bool.self, forKey: .hideQuietMode) ?? false
        hideBluetooth = try c.decodeIfPresent(Bool.self, forKey: .hideBluetooth) ?? false
    }

    /// Mirrors Facet's `StatusBarConfig.validated(archive:)`:
    /// enforces numeric ranges, UTF-8 byte limits, no NUL bytes, and disables non-reviewable flags.
    public func validated(archive: Bool, fieldPrefix: String = "status") throws -> PortableStatusBarConfig {
        guard (0...100).contains(battery) else {
            throw ConfigMigrationError.invalidField(path: "\(fieldPrefix).battery", reason: "Must be in 0...100.")
        }
        guard (0...4).contains(gsmBars) else {
            throw ConfigMigrationError.invalidField(path: "\(fieldPrefix).gsmBars", reason: "Must be in 0...4.")
        }
        guard (0...4).contains(secondaryGsmBars) else {
            throw ConfigMigrationError.invalidField(path: "\(fieldPrefix).secondaryGsmBars", reason: "Must be in 0...4.")
        }
        guard (0...3).contains(wifiBars) else {
            throw ConfigMigrationError.invalidField(path: "\(fieldPrefix).wifiBars", reason: "Must be in 0...3.")
        }
        guard (0...15).contains(cellularType) else {
            throw ConfigMigrationError.invalidField(path: "\(fieldPrefix).cellularType", reason: "Must be in 0...15.")
        }
        let strings: [(String, String)] = [
            ("carrier", carrier),
            ("secondaryCarrier", secondaryCarrier),
            ("carrierBadge", carrierBadge),
            ("secondaryCarrierBadge", secondaryCarrierBadge),
            ("time", time),
            ("breadcrumb", breadcrumb)
        ]
        for (name, text) in strings {
            guard text.utf8.count <= 1024 && !text.contains("\0") else {
                throw ConfigMigrationError.invalidField(
                    path: "\(fieldPrefix).\(name)",
                    reason: "Must be <= 1024 UTF-8 bytes and contain no NUL characters."
                )
            }
        }

        var copy = self
        copy.breadcrumbOn = false
        if !archive {
            copy.hideVPN = false
            copy.hideLocation = false
            copy.hideRotationLock = false
            copy.hideAlarm = false
            copy.hideRingerSilence = false
            copy.hideQuietMode = false
            copy.hideBluetooth = false
        }
        return copy
    }
}

public struct PortableStatusPreset: Codable, Sendable, Hashable, Identifiable {
    public let name: String
    public let config: PortableStatusBarConfig

    public var id: String { name.lowercased() }

    public init(name: String, config: PortableStatusBarConfig) {
        self.name = name
        self.config = config
    }

    public static func validated(
        _ presets: [PortableStatusPreset],
        archive: Bool
    ) throws -> [PortableStatusPreset] {
        var seenNames = Set<String>()
        return try presets.enumerated().map { index, preset in
            let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 48 else {
                throw ConfigMigrationError.invalidField(
                    path: "presets[\(index)].name",
                    reason: "Preset name must be 1 to 48 characters."
                )
            }
            guard seenNames.insert(trimmed.lowercased()).inserted else {
                throw ConfigMigrationError.invalidField(
                    path: "presets[\(index)].name",
                    reason: "Duplicate preset name: \(trimmed)"
                )
            }
            let validatedConfig = try preset.config.validated(
                archive: archive,
                fieldPrefix: "presets[\(index)].config"
            )
            return PortableStatusPreset(name: trimmed, config: validatedConfig)
        }
    }
}

public struct FacetPortableSettingsWire: Codable, Sendable, Hashable {
    public let version: Int
    public let status: PortableStatusBarConfig
    public let presets: [PortableStatusPreset]
    public let preferences: [String: Bool]

    public init(
        version: Int = 1,
        status: PortableStatusBarConfig,
        presets: [PortableStatusPreset],
        preferences: [String: Bool]
    ) {
        self.version = version
        self.status = status
        self.presets = presets
        self.preferences = preferences
    }
}

public struct ToolConfigRecord: Codable, Sendable, Hashable {
    public let sourceTool: UpstreamToolSource
    public let sourceSchemaVersion: Int
    /// Explicitly present keys mapped by key name, preserving value type and explicit `false`.
    public var entries: [String: TypedConfigEntry]
    /// Known keys for this tool that were explicitly observed as absent/missing in the imported payload.
    public var missingKnownKeys: [String]
    /// Unknown keys preserved verbatim with original JSON types.
    public var unknownFields: [String: ConfigJSONValue]
    public var lastMigratedAt: Date

    public init(
        sourceTool: UpstreamToolSource,
        sourceSchemaVersion: Int,
        entries: [String: TypedConfigEntry] = [:],
        missingKnownKeys: [String] = [],
        unknownFields: [String: ConfigJSONValue] = [:],
        lastMigratedAt: Date = Date()
    ) {
        self.sourceTool = sourceTool
        self.sourceSchemaVersion = sourceSchemaVersion
        self.entries = entries
        self.missingKnownKeys = missingKnownKeys.sorted()
        self.unknownFields = unknownFields
        self.lastMigratedAt = lastMigratedAt
    }

    public func presence(of key: String) -> KeyPresence {
        if let entry = entries[key] {
            return entry.presence
        }
        return .missing
    }
}

public enum ConfigStoreAccessMode: Codable, Sendable, Hashable {
    case readWrite
    case readOnlyFutureVersion(foundVersion: Int, maxSupportedVersion: Int)

    public var isReadOnly: Bool {
        if case .readOnlyFutureVersion = self { return true }
        return false
    }
}

public struct OsmiumConfigState: Codable, Sendable, Hashable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var statusBar: PortableStatusBarConfig
    public var statusPresets: [PortableStatusPreset]
    /// Presence metadata for status bar fields (explicitly present vs missing in source).
    public var statusBarPresence: [String: KeyPresence]
    /// Per-tool migrated settings preserving source attribution, types, missing-vs-false, and unknown fields.
    public var toolConfigs: [UpstreamToolSource: ToolConfigRecord]
    /// Unknown top-level fields preserved across migrations and round-trip exports.
    public var unknownTopLevelFields: [String: ConfigJSONValue]
    /// Completed migration IDs for idempotent reentrant execution.
    public var appliedMigrationIDs: [String]
    public var updatedAt: Date

    public init(
        schemaVersion: Int = OsmiumConfigState.currentSchemaVersion,
        statusBar: PortableStatusBarConfig = PortableStatusBarConfig(),
        statusPresets: [PortableStatusPreset] = [],
        statusBarPresence: [String: KeyPresence] = [:],
        toolConfigs: [UpstreamToolSource: ToolConfigRecord] = [:],
        unknownTopLevelFields: [String: ConfigJSONValue] = [:],
        appliedMigrationIDs: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.statusBar = statusBar
        self.statusPresets = statusPresets
        self.statusBarPresence = statusBarPresence
        self.toolConfigs = toolConfigs
        self.unknownTopLevelFields = unknownTopLevelFields
        self.appliedMigrationIDs = appliedMigrationIDs
        self.updatedAt = updatedAt
    }
}

public struct ConfigStoreInspection: Sendable, Hashable {
    public let accessMode: ConfigStoreAccessMode
    public let schemaVersion: Int
    public let rawSHA256: String?
    public let state: OsmiumConfigState?
    public let rawDocument: ConfigJSONValue?

    public init(
        accessMode: ConfigStoreAccessMode,
        schemaVersion: Int,
        rawSHA256: String?,
        state: OsmiumConfigState?,
        rawDocument: ConfigJSONValue?
    ) {
        self.accessMode = accessMode
        self.schemaVersion = schemaVersion
        self.rawSHA256 = rawSHA256
        self.state = state
        self.rawDocument = rawDocument
    }
}

public struct ConfigImportOptions: Sendable, Hashable {
    /// Mirrors Facet's `archive` flag (true on iOS 27+ StatusBarOverrides.archive; false strips hidden-icon flags).
    public let supportsStatusBarArchive: Bool
    /// Optional allow-list for active Facet preference switches; disallowed keys are still preserved as non-active typed entries.
    public let allowedFacetPreferenceKeys: Set<String>?
    /// When true, replaces existing status bar presets on Facet/Osmium import; when false, merges by preset ID.
    public let replaceStatusPresets: Bool

    public init(
        supportsStatusBarArchive: Bool = true,
        allowedFacetPreferenceKeys: Set<String>? = nil,
        replaceStatusPresets: Bool = true
    ) {
        self.supportsStatusBarArchive = supportsStatusBarArchive
        self.allowedFacetPreferenceKeys = allowedFacetPreferenceKeys
        self.replaceStatusPresets = replaceStatusPresets
    }
}

public enum ConfigExportFormat: String, Codable, Sendable, Hashable {
    case osmiumBundleV1 = "osmium_bundle_v1"
    case facetPortableV1 = "facet_portable_v1"
}

public struct ConfigExportOptions: Sendable, Hashable {
    public let supportsStatusBarArchive: Bool
    public let allowedFacetPreferenceKeys: Set<String>?

    public init(
        supportsStatusBarArchive: Bool = true,
        allowedFacetPreferenceKeys: Set<String>? = nil
    ) {
        self.supportsStatusBarArchive = supportsStatusBarArchive
        self.allowedFacetPreferenceKeys = allowedFacetPreferenceKeys
    }
}

public struct ConfigExportPackage: Sendable, Hashable {
    public let format: ConfigExportFormat
    public let schemaVersion: Int
    public let data: Data
    public let sha256: String
    public let entryCount: Int

    public init(
        format: ConfigExportFormat,
        schemaVersion: Int,
        data: Data,
        sha256: String,
        entryCount: Int
    ) {
        self.format = format
        self.schemaVersion = schemaVersion
        self.data = data
        self.sha256 = sha256
        self.entryCount = entryCount
    }
}

public struct ConfigImportPreview: Sendable, Hashable {
    public let sourceTool: UpstreamToolSource
    public let schemaVersion: Int
    public let accessMode: ConfigStoreAccessMode
    public let compatibleKeys: [String]
    public let ignoredKeys: [String]
    public let conflictingKeys: [String]
    public let excludedSensitiveKeys: [String]
    public let unknownFields: [String: ConfigJSONValue]
    public let missingKnownKeys: [String]
    public let explicitFalseKeys: [String]
    public let presetCount: Int
    public let payloadSHA256: String

    public var canApply: Bool {
        !accessMode.isReadOnly
    }

    public init(
        sourceTool: UpstreamToolSource,
        schemaVersion: Int,
        accessMode: ConfigStoreAccessMode,
        compatibleKeys: [String],
        ignoredKeys: [String],
        conflictingKeys: [String],
        excludedSensitiveKeys: [String],
        unknownFields: [String: ConfigJSONValue],
        missingKnownKeys: [String],
        explicitFalseKeys: [String],
        presetCount: Int,
        payloadSHA256: String
    ) {
        self.sourceTool = sourceTool
        self.schemaVersion = schemaVersion
        self.accessMode = accessMode
        self.compatibleKeys = compatibleKeys.sorted()
        self.ignoredKeys = ignoredKeys.sorted()
        self.conflictingKeys = conflictingKeys.sorted()
        self.excludedSensitiveKeys = excludedSensitiveKeys.sorted()
        self.unknownFields = unknownFields
        self.missingKnownKeys = missingKnownKeys.sorted()
        self.explicitFalseKeys = explicitFalseKeys.sorted()
        self.presetCount = presetCount
        self.payloadSHA256 = payloadSHA256
    }
}

public enum ConfigMigrationStatus: String, Codable, Sendable, Hashable {
    case applied
    case alreadyApplied
    case resumedAndApplied
}

public struct ConfigMigrationReceipt: Codable, Sendable, Hashable {
    public let migrationID: String
    public let status: ConfigMigrationStatus
    public let sourceTool: UpstreamToolSource
    public let sourceSchemaVersion: Int
    public let resultingStoreSHA256: String
    public let snapshotSHA256: String?
    public let excludedSensitiveKeys: [String]
    public let preservedUnknownFieldCount: Int

    public init(
        migrationID: String,
        status: ConfigMigrationStatus,
        sourceTool: UpstreamToolSource,
        sourceSchemaVersion: Int,
        resultingStoreSHA256: String,
        snapshotSHA256: String?,
        excludedSensitiveKeys: [String],
        preservedUnknownFieldCount: Int
    ) {
        self.migrationID = migrationID
        self.status = status
        self.sourceTool = sourceTool
        self.sourceSchemaVersion = sourceSchemaVersion
        self.resultingStoreSHA256 = resultingStoreSHA256
        self.snapshotSHA256 = snapshotSHA256
        self.excludedSensitiveKeys = excludedSensitiveKeys
        self.preservedUnknownFieldCount = preservedUnknownFieldCount
    }
}

public enum ConfigMigrationJournalState: String, Codable, Sendable, Hashable {
    case inProgress
    case completed
    case rolledBack
    case failed
}

public struct ConfigMigrationJournalEntry: Codable, Sendable, Hashable {
    public let migrationID: String
    public let sourceTool: UpstreamToolSource
    public let sourceSchemaVersion: Int
    public var state: ConfigMigrationJournalState
    public let snapshotRelativePath: String?
    public let snapshotSHA256: String?
    public let stagedRelativePath: String?
    public let stagedSHA256: String?
    public let excludedSensitiveKeys: [String]
    public let preservedUnknownFieldCount: Int
    public let createdAt: Date
    public var updatedAt: Date
    public var failureReason: String?

    public init(
        migrationID: String,
        sourceTool: UpstreamToolSource,
        sourceSchemaVersion: Int,
        state: ConfigMigrationJournalState,
        snapshotRelativePath: String?,
        snapshotSHA256: String?,
        stagedRelativePath: String?,
        stagedSHA256: String?,
        excludedSensitiveKeys: [String],
        preservedUnknownFieldCount: Int,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        failureReason: String? = nil
    ) {
        self.migrationID = migrationID
        self.sourceTool = sourceTool
        self.sourceSchemaVersion = sourceSchemaVersion
        self.state = state
        self.snapshotRelativePath = snapshotRelativePath
        self.snapshotSHA256 = snapshotSHA256
        self.stagedRelativePath = stagedRelativePath
        self.stagedSHA256 = stagedSHA256
        self.excludedSensitiveKeys = excludedSensitiveKeys
        self.preservedUnknownFieldCount = preservedUnknownFieldCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.failureReason = failureReason
    }
}

/// Known preference key catalogs across the five upstream tools so missing keys
/// can be distinguished from explicit `false` values during versioned import.
public enum UpstreamToolSchemaCatalog {
    public static let maxByteLimit = 2 * 1024 * 1024

    public static let facetKnownPreferences: Set<String> = [
        "SBAlwaysShowSystemApertureInSnapshots",
        "SBSuppressDynamicIslandCompletely",
        "SBShowAuthenticationEngineeringUI",
        "SBNeverBreadcrumb",
        "SBShowSupervisionTextOnLockScreen",
        "SBDontLockAfterCrash",
        "SBHideACPower",
        "SBDontDimOrLockOnAC",
        "SBHideLowPowerAlerts",
        "AppleICUTimeFormatStrings",
        "SBStatusBarSingleTapOpensControlCenter",
        "SBShowRSSI",
        "UIStatusBarShowBuildVersion",
        "SBDisableClockIconSecondsHand",
        "SBSuppressNoSimAlert",
        "SBAllowNotificationsDuringScreenSharing",
        "SBForceAllAppsToSupportLimitedResizing",
        "SBDisableIconFlyInAnimation",
        "SBDisableSnapshots",
        "SBDisableParallax",
        "SBSuppressAppShortcutTruncation",
        "EnableWakeGestureHaptic",
        "CAEnableExternalHighRefreshRateAndVRR",
        "DebugUnlimitedTabsEnabled",
        "WBSAutoDarkModeEnabled",
        "UseContinuity",
        "AnnounceAllPastes",
        "PlaySoundOnPaste",
        "AXSBackTapConfirmationBannerEnabled",
        "AXSHapticMusicEnhancedPercussion",
        "AXSHapticMusicEnhancedVocals",
        "AXSAssistiveTouchBubbleModeEnabled",
        "CAMUserPreferenceEnableHistogram",
        "CAMUserPreferenceEnableZoomPIP",
        "CAMUserPreferenceEnableCaptureIndicators",
        "CAMUserPreferenceAlwaysShowExposureDurationIndicator",
        "CAMUserPreferenceAlwaysShowWhiteBalanceIndicator",
        "CAMUserPreferenceAlwaysShowLensApertureIndicator",
        "CAMUserPreferenceAlwaysShowLensPositionIndicator",
        "CAMUserPreferenceAlwaysShowFrontPIPIndicator",
        "CAMUserPreferenceDisableBurstFromTimer",
        "CAMUserPreferencePreserveAllSettings",
        "CAMUserPreferenceStarburstMitigation",
        "CAMUserPreferenceProvenanceCaptureEnabled",
        "CAMUserPreferenceSolCamShowOrientationOverlay",
        "CAMFeatureDevelopmentDisableAudio",
        "CAMFeatureDevelopmentUsePhoneAltLayout",
        "CAMFeatureDevelopmentFrontRearSimultaneousVideo",
        "CAMFeatureDevelopmentAllowSuperWideTeleNightMode",
        "CAMFeatureDevelopmentAllowCinematicAudio",
        "CAMFeatureDevelopmentAllowTrueVideo",
        "CAMFeatureDevelopmentAllowSmartFraming",
        "CAMFeatureDevelopmentAllowAutoSmartFraming",
        "CAMFeatureDevelopmentPersonalPhotographerSupported",
        "showInternalWidgets",
        "MetalForceHudEnabled",
        "AccessoryDeveloperEnabled"
    ]

    public static let wqFilesKnownPreferences: Set<String> = [
        "WQTheme",
        "WQHomeLayout",
        "WQColoredCardsOff",
        "WQCardColor",
        "WQReopenLastFolderOff",
        "WQRestoreWindows",
        "WQUpdateCheckOff",
        "WQShowItemCounts",
        "WQShowFolderSizes",
        "WQFolderView",
        "WQThumbnailsOff",
        "WQFolderSortKey",
        "WQFolderSortAscending",
        "WQFolderSortFoldersFirst",
        "WQFavoritesOnTop",
        "WQSearchSubfolders",
        "WQSearchLimit",
        "WQContainerFilter",
        "WQLanguage"
    ]

    public static let gestaltXKnownPreferences: Set<String> = [
        "GestaltX.acceptedWelcome.v1",
        "GestaltX.sharedImportNotice.v1",
        "GestaltX.starPrompt.state",
        "GestaltX.preferredBackend",
        "GestaltX.autoReadOnLaunch",
        "GestaltX.showAdvancedKeys"
    ]

    public static let regitelaKnownPreferences: Set<String> = [
        "RegionTarget",
        "ChargeLimitAdded",
        "AlwaysOnAdded",
        "TapToWakeAdded"
    ]

    public static let filzaWorseKnownPreferences: Set<String> = [
        "FilzaShowHiddenFiles",
        "FilzaSortKey",
        "FilzaSortAscending",
        "FilzaFoldersFirst",
        "FilzaShowExtensions",
        "FilzaDarkTheme"
    ]

    public static func knownKeys(for tool: UpstreamToolSource) -> Set<String> {
        switch tool {
        case .facet: return facetKnownPreferences
        case .wqFiles: return wqFilesKnownPreferences
        case .gestaltX: return gestaltXKnownPreferences
        case .regitela: return regitelaKnownPreferences
        case .filzaWorse: return filzaWorseKnownPreferences
        case .osmium:
            return facetKnownPreferences
                .union(wqFilesKnownPreferences)
                .union(gestaltXKnownPreferences)
                .union(regitelaKnownPreferences)
                .union(filzaWorseKnownPreferences)
        }
    }

    private static let sensitiveKeyFragments: [String] = [
        "password",
        "passwd",
        "secret",
        "token",
        "privatekey",
        "private_key",
        "credential",
        "pairingrecord",
        "pairing_record",
        "certificate",
        "certdata",
        "keychain",
        "systembackup",
        "system_backup",
        "backupbytes",
        "imagedata",
        "image_data",
        "appliedstatemarker",
        "applied_state"
    ]

    public static func isSensitiveOrNonPortableKey(_ key: String) -> Bool {
        let normalized = key.lowercased()
        return sensitiveKeyFragments.contains { normalized.contains($0) }
    }
}
