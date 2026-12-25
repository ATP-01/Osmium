// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (StatusBarStore.swift, StatusBarArchive.swift, PortableSettings.swift, StatusBarTool.swift).
import Foundation

public enum StatusOverrideFormat: String, Codable, Sendable, Hashable {
    /// Classic C-struct `statusBarOverrides` (pre-iOS 27).
    case classicStruct
    /// Binary NSKeyedArchiver `StatusBarOverrides.archive` (iOS 27+).
    case keyedArchive

    public var fileName: String {
        switch self {
        case .classicStruct: return "statusBarOverrides"
        case .keyedArchive: return "StatusBarOverrides.archive"
        }
    }

    public static func defaultFor(environment: DeviceEnvironment = .current) -> StatusOverrideFormat {
        environment.usesStatusBarArchive ? .keyedArchive : .classicStruct
    }
}

public enum CellularNetworkType: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case none = 0
    case oneX = 1
    case gprs = 2
    case edge = 3
    case threeG = 4
    case fourG = 5
    case lte = 6
    case fiveGE = 7
    case lteA = 8
    case ltePlus = 9
    case fiveG = 10
    case fiveGPlus = 11
    case fiveGUW = 12
    case fiveGUC = 13
    case satellite = 14
    case fiveGA = 15

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .none: return "None"
        case .oneX: return "1x"
        case .gprs: return "GPRS"
        case .edge: return "EDGE"
        case .threeG: return "3G"
        case .fourG: return "4G"
        case .lte: return "LTE"
        case .fiveGE: return "5GE"
        case .lteA: return "LTE-A"
        case .ltePlus: return "LTE+"
        case .fiveG: return "5G"
        case .fiveGPlus: return "5G+"
        case .fiveGUW: return "5G UW"
        case .fiveGUC: return "5G UC"
        case .satellite: return "Satellite"
        case .fiveGA: return "5GA"
        }
    }
}

public struct StatusBarConfig: Equatable, Codable, Sendable, Hashable {
    public static let maxStringUTF8Bytes = 1024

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

    public init(
        carrierOn: Bool = false,
        carrier: String = "",
        carrierBadgeOn: Bool = false,
        carrierBadge: String = "",
        cellularType: Int = CellularNetworkType.fiveG.rawValue,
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
        cellularType = try c.decodeIfPresent(Int.self, forKey: .cellularType) ?? CellularNetworkType.fiveG.rawValue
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

    public var isEmpty: Bool { self == StatusBarConfig() }

    public var hasHiddenIcons: Bool {
        hideVPN || hideLocation || hideRotationLock || hideAlarm || hideRingerSilence || hideQuietMode || hideBluetooth
    }

    public var hasCarrierName: Bool {
        (carrierOn && !carrier.isEmpty) || (secondaryCarrierOn && !secondaryCarrier.isEmpty)
    }

    public var hasAnyArchiveOverride: Bool {
        hasCarrierName
            || carrierBadgeOn
            || secondaryCarrierBadgeOn
            || (timeOn && !time.isEmpty)
            || batteryOn
            || gsmOn
            || secondaryGsmOn
            || wifiOn
            || (breadcrumbOn && !breadcrumb.isEmpty)
            || hasHiddenIcons
    }

    public func removesLastOverride(from previous: StatusBarConfig) -> Bool {
        previous.hasAnyArchiveOverride && !hasAnyArchiveOverride
            && !carrierOn && !secondaryCarrierOn && !carrierBadgeOn && !secondaryCarrierBadgeOn
            && !timeOn && !breadcrumbOn
    }

    public func validate(for format: StatusOverrideFormat, sanitizeForImport: Bool = false) throws -> StatusBarConfig {
        guard (0...100).contains(battery),
              (0...4).contains(gsmBars),
              (0...4).contains(secondaryGsmBars),
              (0...3).contains(wifiBars),
              (0...15).contains(cellularType) else {
            throw SystemTweaksError.invalidValue("Status bar numeric fields out of valid range.")
        }
        let strings = [carrier, secondaryCarrier, carrierBadge, secondaryCarrierBadge, time, breadcrumb]
        for text in strings {
            guard text.utf8.count <= Self.maxStringUTF8Bytes, !text.contains("\0") else {
                throw SystemTweaksError.invalidValue("Status bar text must be <= \(Self.maxStringUTF8Bytes) UTF-8 bytes without NUL characters.")
            }
        }
        var result = self
        if sanitizeForImport {
            // Never enable breadcrumb automatically on import; keep disabled until explicitly reviewed.
            result.breadcrumbOn = false
            if format == .classicStruct {
                result.hideVPN = false
                result.hideLocation = false
                result.hideRotationLock = false
                result.hideAlarm = false
                result.hideRingerSilence = false
                result.hideQuietMode = false
                result.hideBluetooth = false
            }
        }
        return result
    }
}

public struct StatusBarPreset: Codable, Identifiable, Equatable, Sendable, Hashable {
    public static let maxNameLength = 48
    public static let maxSerializedBytes = 2 * 1024 * 1024

    public let name: String
    public let config: StatusBarConfig

    public var id: String { name.lowercased() }

    public init(name: String, config: StatusBarConfig) {
        self.name = name
        self.config = config
    }

    public static func validateList(
        _ presets: [StatusBarPreset],
        format: StatusOverrideFormat,
        sanitizeForImport: Bool = false
    ) throws -> [StatusBarPreset] {
        var seen = Set<String>()
        var validated: [StatusBarPreset] = []
        validated.reserveCapacity(presets.count)
        for preset in presets {
            let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maxNameLength else {
                throw SystemTweaksError.invalidValue("Status bar preset name must be 1–\(maxNameLength) characters.")
            }
            guard seen.insert(trimmed.lowercased()).inserted else {
                throw SystemTweaksError.invalidValue("Duplicate status bar preset name '\(trimmed)'.")
            }
            let validConfig = try preset.config.validate(for: format, sanitizeForImport: sanitizeForImport)
            validated.append(StatusBarPreset(name: trimmed, config: validConfig))
        }
        let encoded = try JSONEncoder().encode(validated)
        guard encoded.count <= maxSerializedBytes else {
            throw SystemTweaksError.invalidValue("Status bar presets exceed 2 MB limit.")
        }
        return validated
    }
}

public struct StatusBarClassicDescription: Sendable, Equatable, Hashable {
    public let valid: Bool
    public let size: Int
    public let expectedSize: Int
    public let overrideServiceString: Bool
    public let serviceString: String
    public let serviceCrossfadeString: String
    public let overrideSecondaryServiceString: Bool
    public let secondaryServiceString: String
    public let overridePrimaryServiceBadgeString: Bool
    public let primaryServiceBadgeString: String
    public let overrideSecondaryServiceBadgeString: Bool
    public let secondaryServiceBadgeString: String
    public let overrideTimeString: Bool
    public let timeString: String
    public let overrideBatteryCapacity: Bool
    public let batteryCapacity: Int32
    public let overrideGSMBars: Bool
    public let gsmBars: Int32
    public let overrideSecondaryGSMBars: Bool
    public let secondaryGSMBars: Int32
    public let overrideWiFiBars: Bool
    public let wifiBars: Int32
    public let overrideBreadcrumb: Bool
    public let breadcrumbTitle: String

    public init(
        valid: Bool,
        size: Int,
        expectedSize: Int,
        overrideServiceString: Bool = false,
        serviceString: String = "",
        serviceCrossfadeString: String = "",
        overrideSecondaryServiceString: Bool = false,
        secondaryServiceString: String = "",
        overridePrimaryServiceBadgeString: Bool = false,
        primaryServiceBadgeString: String = "",
        overrideSecondaryServiceBadgeString: Bool = false,
        secondaryServiceBadgeString: String = "",
        overrideTimeString: Bool = false,
        timeString: String = "",
        overrideBatteryCapacity: Bool = false,
        batteryCapacity: Int32 = 0,
        overrideGSMBars: Bool = false,
        gsmBars: Int32 = 0,
        overrideSecondaryGSMBars: Bool = false,
        secondaryGSMBars: Int32 = 0,
        overrideWiFiBars: Bool = false,
        wifiBars: Int32 = 0,
        overrideBreadcrumb: Bool = false,
        breadcrumbTitle: String = ""
    ) {
        self.valid = valid
        self.size = size
        self.expectedSize = expectedSize
        self.overrideServiceString = overrideServiceString
        self.serviceString = serviceString
        self.serviceCrossfadeString = serviceCrossfadeString
        self.overrideSecondaryServiceString = overrideSecondaryServiceString
        self.secondaryServiceString = secondaryServiceString
        self.overridePrimaryServiceBadgeString = overridePrimaryServiceBadgeString
        self.primaryServiceBadgeString = primaryServiceBadgeString
        self.overrideSecondaryServiceBadgeString = overrideSecondaryServiceBadgeString
        self.secondaryServiceBadgeString = secondaryServiceBadgeString
        self.overrideTimeString = overrideTimeString
        self.timeString = timeString
        self.overrideBatteryCapacity = overrideBatteryCapacity
        self.batteryCapacity = batteryCapacity
        self.overrideGSMBars = overrideGSMBars
        self.gsmBars = gsmBars
        self.overrideSecondaryGSMBars = overrideSecondaryGSMBars
        self.secondaryGSMBars = secondaryGSMBars
        self.overrideWiFiBars = overrideWiFiBars
        self.wifiBars = wifiBars
        self.overrideBreadcrumb = overrideBreadcrumb
        self.breadcrumbTitle = breadcrumbTitle
    }
}

public struct StatusOverrideResult: Sendable, Equatable {
    public let format: StatusOverrideFormat
    public let removed: Bool
    public let receipts: [WriteReceipt]
    public let activation: ActivationRequirement

    public init(
        format: StatusOverrideFormat,
        removed: Bool,
        receipts: [WriteReceipt],
        activation: ActivationRequirement
    ) {
        self.format = format
        self.removed = removed
        self.receipts = receipts
        self.activation = activation
    }
}

public protocol StatusOverrideRepositoryProtocol: Sendable {
    var activeFormat: StatusOverrideFormat { get }

    func apply(_ config: StatusBarConfig, previous: StatusBarConfig?) async throws -> StatusOverrideResult
    func restoreActiveOverride() async throws -> StatusOverrideResult
    func restoreAllFormats() async throws -> StatusOverrideResult
    func loadPresets() async throws -> [StatusBarPreset]
    func savePresets(_ presets: [StatusBarPreset]) async throws -> [StatusBarPreset]
}
