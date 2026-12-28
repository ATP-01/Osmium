// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltDocument.swift, MobileGestaltCacheLayout.swift,
// DeviceCacheOptions.swift, Capabilities.swift) and Regitela (Region.swift, GestaltFeature.swift).
import Foundation

public enum GestaltKeys {
    public static let defaultDevicePath = "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist"
    public static let artwork = "oPeik/9e8lQWMszEjbPzng"
    public static let artworkDeviceSubType = "ArtworkDeviceSubType"
    public static let artworkProductDescription = "ArtworkDeviceProductDescription"
    public static let marketingName = "Z/dqyWS6OZTRy10UcmUAhw"
    public static let deviceClassDescription = "bbtR9jQx50Fv5Af/affNtA"
    public static let regionCode = "h63QSdBCiT/z0WU6rdQv6Q"
    public static let regionInfo = "zHeENZu+wbg7PUprwNwBWg"
    public static let legacyRegionInfo = "yK+xavymRGZ3xWc1tb8XDg"
    public static let productType = "h9jDsbgj7xIVeIQ8S3/X3Q"
    public static let modelNumber = "97JDvERpVwO+GHtthIh7hA"
    public static let hardwareModel = "oYicEKzVTz4/CxxE05pEgQ"
    public static let cpu = "5pYKlGnYYBzGvAlIU8RjEQ"
    public static let siriMode = "a3n5T9sFtlyQ74NEp9ESxg"
    public static let dynamicIslandCapability = "YlEtTtHlNesRBMal1CqRaA"
    public static let uniqueDeviceIDHash = "re6Zb+zwFKJNlkQTUeT+/w"
    public static let serialNumberHash = "VasUgeSzVyHdB27g2XpN0g"
    public static let uniqueChipIDHash = "TF31PAB6aO8KAbPyNKSxKA"
    public static let wapiKey = "hiHut/WR+B9Lx/vd0WyeNg"
    public static let greenTeaKey = "iyfxmLogGVIaH7aEgqwcIA"
    public static let notGreenTeaKey = "4snMZS8LJkSctKypt2m+xA"

    public static let hardwareIdentity = [productType, hardwareModel, cpu, modelNumber]
    public static let deviceIdentityKeys = [
        "UniqueDeviceID", uniqueDeviceIDHash,
        "SerialNumber", serialNumberHash,
        "UniqueChipID", uniqueChipIDHash
    ]
    public static let modelNameLinkedKeys = [marketingName, deviceClassDescription]
}

public enum GestaltDocumentSource: String, Codable, Sendable, Hashable {
    case device
    case local
}

public struct GestaltCacheGeneration: Codable, Sendable, Equatable, Hashable {
    public let cacheUUID: String?
    public let cacheVersion: String?
    public let cacheDataByteCount: Int?

    public init(cacheUUID: String?, cacheVersion: String?, cacheDataByteCount: Int?) {
        self.cacheUUID = cacheUUID
        self.cacheVersion = cacheVersion
        self.cacheDataByteCount = cacheDataByteCount
    }

    public func matches(_ other: GestaltCacheGeneration) -> Bool {
        switch (cacheUUID, other.cacheUUID) {
        case (nil, nil):
            break
        case (let a?, let b?) where a.caseInsensitiveCompare(b) == .orderedSame:
            break
        default:
            return false
        }
        if cacheVersion != other.cacheVersion {
            return false
        }
        if cacheDataByteCount != other.cacheDataByteCount {
            return false
        }
        return true
    }

    public func matchesStrictRestoreTarget(_ other: GestaltCacheGeneration) -> Bool {
        guard let a = cacheUUID, !a.isEmpty,
              let b = other.cacheUUID, !b.isEmpty,
              a.caseInsensitiveCompare(b) == .orderedSame,
              let lenA = cacheDataByteCount,
              let lenB = other.cacheDataByteCount,
              lenA == lenB,
              cacheVersion == other.cacheVersion else {
            return false
        }
        return true
    }
}

/// One libMobileGestalt query descriptor: where a key's effective answer
/// lives in `CacheData` (8-byte slot at `index * 8`, validity byte at
/// `slotCount * 8 + index`) and its declared value type (11 = boolean).
public struct GestaltQueryDescriptor: Codable, Equatable, Sendable, Hashable {
    public let index: Int
    public let type: UInt32

    public init(index: Int, type: UInt32) {
        self.index = index
        self.type = type
    }
}

public struct MobileGestaltCacheLayout: Codable, Equatable, Sendable, Hashable {
    public let uuid: String
    public let slotCount: Int
    public let greenTeaIndex: Int
    public let notGreenTeaIndex: Int
    public var wapiIndex: Int?
    /// Key -> descriptor map recovered by scanning the loaded
    /// libMobileGestalt image. Empty for the static verified profile, where
    /// only the green-tea/not-green-tea/WAPI slots are known.
    public var descriptors: [String: GestaltQueryDescriptor]

    public init(
        uuid: String,
        slotCount: Int,
        greenTeaIndex: Int,
        notGreenTeaIndex: Int,
        wapiIndex: Int? = nil,
        descriptors: [String: GestaltQueryDescriptor] = [:]
    ) {
        self.uuid = uuid
        self.slotCount = slotCount
        self.greenTeaIndex = greenTeaIndex
        self.notGreenTeaIndex = notGreenTeaIndex
        self.wapiIndex = wapiIndex
        self.descriptors = descriptors
    }

    public var wapiOffset: Int? { wapiIndex.map { $0 * 8 } }
    public var byteCount: Int { slotCount * 9 }
    public var greenTeaOffset: Int { greenTeaIndex * 8 }
    public var notGreenTeaOffset: Int { notGreenTeaIndex * 8 }

    public func validityOffset(for index: Int) -> Int {
        slotCount * 8 + index
    }

    /// Verified 720-slot profile from GestaltX.
    public static let originalProfile = Self(
        uuid: "7F1DF278-18B7-4E5A-8425-09E8830DE9AF",
        slotCount: 720,
        greenTeaIndex: 383,
        notGreenTeaIndex: 506,
        wapiIndex: 694
    )
}

public enum CacheOptionChoice: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case keep
    case enable
    case restoreOriginal
    case chinaDefault

    public var id: Int { rawValue }
}

public enum WAPIChoice: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case keep
    case disable
    case restoreOriginal
    case chinaDefault

    public var id: Int { rawValue }
}

public struct CachedOptionFlags: Equatable, Codable, Sendable, Hashable {
    public let greenTea: Bool
    public let notGreenTea: Bool

    public init(greenTea: Bool, notGreenTea: Bool) {
        self.greenTea = greenTea
        self.notGreenTea = notGreenTea
    }

    public static let enabled = Self(greenTea: false, notGreenTea: true)
    public static let restricted = Self(greenTea: true, notGreenTea: false)
}

public struct CachedOptionsOriginal: Codable, Equatable, Sendable, Hashable {
    public let productType: String
    public let build: String
    public let layoutUUID: String
    public let flags: CachedOptionFlags

    public init(productType: String, build: String, layoutUUID: String, flags: CachedOptionFlags) {
        self.productType = productType
        self.build = build
        self.layoutUUID = layoutUUID
        self.flags = flags
    }
}

public struct WAPIOriginal: Codable, Equatable, Sendable, Hashable {
    public let layoutUUID: String
    public let enabled: Bool

    public init(layoutUUID: String, enabled: Bool) {
        self.layoutUUID = layoutUUID
        self.enabled = enabled
    }
}

public struct CachedBooleanChange: Identifiable, Sendable, Equatable, Hashable {
    public let name: String
    public let offset: Int
    public let before: Bool
    public let after: Bool

    public var id: Int { offset }

    public init(name: String, offset: Int, before: Bool, after: Bool) {
        self.name = name
        self.offset = offset
        self.before = before
        self.after = after
    }
}

public struct DeviceEnvironment: Sendable, Equatable, Hashable {
    public let osMajor: Int
    /// Minor OS version (27.3 -> 3); compatibility rules that
    /// turn on a point release need it, major-only callers
    /// keep the default.
    public let osMinor: Int
    public let iPhoneMajor: Int?
    /// Exact model identifier ("iPhone14,2" = 13 Pro); empty
    /// when the caller only knows the family.
    public let machineIdentifier: String
    public let isUnsandboxed: Bool

    public init(
        osMajor: Int, iPhoneMajor: Int?, isUnsandboxed: Bool = false,
        osMinor: Int = 0, machineIdentifier: String = ""
    ) {
        self.osMajor = osMajor
        self.osMinor = osMinor
        self.iPhoneMajor = iPhoneMajor
        self.machineIdentifier = machineIdentifier
        self.isUnsandboxed = isUnsandboxed
    }

    /// Whether `com.apple.springboard` may be attempted as a write target.
    ///
    /// Facet semantics: on iOS 27 sandbox (certificate) installs the
    /// springboard plist is not writable — only unsandboxed
    /// (TrollStore) installs or iOS < 27 can write it. Attempting it
    /// anyway burns serialized daemon acquisitions on a known refusal
    /// and, in restore paths, turns a successful Global restore into
    /// a false failure. `.GlobalPreferences` is the primary domain.
    public var springboardDomainWritable: Bool {
        isUnsandboxed || osMajor < 27
    }

    public var usesStatusBarArchive: Bool {
        osMajor >= 27
    }

    public static func parseIPhoneMajor(machineIdentifier: String) -> Int? {
        guard machineIdentifier.hasPrefix("iPhone") else { return nil }
        let digits = machineIdentifier.dropFirst("iPhone".count).prefix { $0.isNumber }
        return Int(digits)
    }

    /// Machine identifier and OS version cannot change
    /// inside a process; cache instead of an uname syscall
    /// per capability row render.
    private static let cachedCurrent: DeviceEnvironment = {
        var sys = utsname()
        uname(&sys)
        let machine = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return DeviceEnvironment(
            osMajor: version.majorVersion,
            iPhoneMajor: parseIPhoneMajor(machineIdentifier: machine),
            isUnsandboxed: false,
            osMinor: version.minorVersion,
            machineIdentifier: machine
        )
    }()

    public static var current: DeviceEnvironment { cachedCurrent }
}

public enum CapabilityCategory: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case display = "Display"
    case device = "Device"
    case ipad = "iPad"
    case intelligence = "Intelligence"
    case advanced = "Advanced"

    public var id: String { rawValue }
}

public enum PresetChoice: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case keep
    case enable
    case disable
    case removeAdded

    public var id: Int { rawValue }
}

public enum DynamicIslandSubtype: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case keep = 0
    case iPhone14Pro = 2556
    case iPhone14ProMax = 2796
    case iPhoneAir = 2736
    case iPhone16Pro = 2622
    case iPhone16ProMax = 2868

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .keep: return "Keep Current"
        case .iPhone14Pro: return "iPhone 14 Pro · 2556"
        case .iPhone14ProMax: return "iPhone 14 Pro Max · 2796"
        case .iPhoneAir: return "iPhone Air · 2736"
        case .iPhone16Pro: return "iPhone 16 Pro · 2622"
        case .iPhone16ProMax: return "iPhone 16 Pro Max · 2868"
        }
    }
}

public enum RegionCatalogSource: String, Codable, Sendable, Hashable {
    case gestaltX
    case regitela
    case custom
}

public struct RegionPreset: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let source: RegionCatalogSource
    public let countryCode: String
    public let title: String
    public let code: String
    public let salesInfo: String

    public init(
        id: String,
        source: RegionCatalogSource,
        countryCode: String,
        title: String,
        code: String,
        salesInfo: String
    ) {
        self.id = id
        self.source = source
        self.countryCode = countryCode
        self.title = title
        self.code = code
        self.salesInfo = salesInfo
    }

    public static let keep = RegionPreset(
        id: "keep",
        source: .custom,
        countryCode: "",
        title: "Keep Current",
        code: "",
        salesInfo: ""
    )

    public static let restoreOriginal = RegionPreset(
        id: "restoreOriginal", source: .custom, countryCode: "",
        title: "Restore Original", code: "", salesInfo: "")

    /// GestaltX region presets (preserves HK as ZA / ZA/A).
    public static let gestaltXPresets: [RegionPreset] = [
        .init(id: "gestaltx.US", source: .gestaltX, countryCode: "US", title: "United States", code: "LL", salesInfo: "LL/A"),
        .init(id: "gestaltx.HK", source: .gestaltX, countryCode: "HK", title: "Hong Kong (GestaltX)", code: "ZA", salesInfo: "ZA/A"),
        .init(id: "gestaltx.JP", source: .gestaltX, countryCode: "JP", title: "Japan", code: "J", salesInfo: "J/A"),
        .init(id: "gestaltx.CN", source: .gestaltX, countryCode: "CN", title: "China (Mainland)", code: "CH", salesInfo: "CH/A"),
        .init(id: "gestaltx.TW", source: .gestaltX, countryCode: "TW", title: "Taiwan", code: "TA", salesInfo: "TA/A"),
        .init(id: "gestaltx.UK", source: .gestaltX, countryCode: "GB", title: "United Kingdom", code: "B", salesInfo: "B/A"),
        .init(id: "gestaltx.CA", source: .gestaltX, countryCode: "CA", title: "Canada", code: "C", salesInfo: "C/A")
    ]

    /// Regitela 15-region catalog (preserves HK as ZP / ZP/A and SG as ZA / ZA/A).
    public static let regitelaPresets: [RegionPreset] = [
        .init(id: "regitela.US", source: .regitela, countryCode: "US", title: "United States", code: "LL", salesInfo: "LL/A"),
        .init(id: "regitela.JP", source: .regitela, countryCode: "JP", title: "Japan", code: "J", salesInfo: "J/A"),
        .init(id: "regitela.CN", source: .regitela, countryCode: "CN", title: "China (Mainland)", code: "CH", salesInfo: "CH/A"),
        .init(id: "regitela.HK", source: .regitela, countryCode: "HK", title: "Hong Kong (Regitela)", code: "ZP", salesInfo: "ZP/A"),
        .init(id: "regitela.TW", source: .regitela, countryCode: "TW", title: "Taiwan", code: "TA", salesInfo: "TA/A"),
        .init(id: "regitela.KR", source: .regitela, countryCode: "KR", title: "South Korea", code: "KH", salesInfo: "KH/A"),
        .init(id: "regitela.GB", source: .regitela, countryCode: "GB", title: "United Kingdom", code: "B", salesInfo: "B/A"),
        .init(id: "regitela.DE", source: .regitela, countryCode: "DE", title: "Germany", code: "D", salesInfo: "D/A"),
        .init(id: "regitela.FR", source: .regitela, countryCode: "FR", title: "France", code: "FN", salesInfo: "FN/A"),
        .init(id: "regitela.CA", source: .regitela, countryCode: "CA", title: "Canada", code: "C", salesInfo: "C/A"),
        .init(id: "regitela.AU", source: .regitela, countryCode: "AU", title: "Australia", code: "X", salesInfo: "X/A"),
        .init(id: "regitela.SG", source: .regitela, countryCode: "SG", title: "Singapore (Regitela)", code: "ZA", salesInfo: "ZA/A"),
        .init(id: "regitela.IN", source: .regitela, countryCode: "IN", title: "India", code: "HN", salesInfo: "HN/A"),
        .init(id: "regitela.VN", source: .regitela, countryCode: "VN", title: "Vietnam", code: "VN", salesInfo: "VN/A"),
        .init(id: "regitela.AE", source: .regitela, countryCode: "AE", title: "United Arab Emirates", code: "AE", salesInfo: "AE/A")
    ]

    public static func custom(code: String, salesInfo: String) -> RegionPreset {
        RegionPreset(
            id: "custom.\(code).\(salesInfo)",
            source: .custom,
            countryCode: "",
            title: "Custom (\(code) / \(salesInfo))",
            code: code,
            salesInfo: salesInfo
        )
    }
}

public enum SalesRegionWritePolicy: String, Codable, Sendable, Hashable {
    /// GestaltX policy: updates existing sales key(s), or writes `regionInfo` if neither exists.
    case updateOrInsertPrimary
    /// Regitela policy: only modifies an already-present sales key so iOS 27 does not rebuild cache at boot.
    case updateExistingOnly
}

public struct RegionSelection: Codable, Sendable, Equatable, Hashable {
    public let salesRegion: RegionPreset?
    public let standaloneRegionCode: RegionPreset?
    public let salesWritePolicy: SalesRegionWritePolicy
    public let allowCodeMismatchOverride: Bool

    public init(
        salesRegion: RegionPreset? = nil,
        standaloneRegionCode: RegionPreset? = nil,
        salesWritePolicy: SalesRegionWritePolicy = .updateOrInsertPrimary,
        allowCodeMismatchOverride: Bool = false
    ) {
        self.salesRegion = salesRegion
        self.standaloneRegionCode = standaloneRegionCode
        self.salesWritePolicy = salesWritePolicy
        self.allowCodeMismatchOverride = allowCodeMismatchOverride
    }

    public static func preset(
        _ preset: RegionPreset,
        salesWritePolicy: SalesRegionWritePolicy? = nil
    ) -> RegionSelection {
        let resolvedPolicy = salesWritePolicy ?? (preset.source == .regitela ? .updateExistingOnly : .updateOrInsertPrimary)
        return RegionSelection(
            salesRegion: preset,
            standaloneRegionCode: nil,
            salesWritePolicy: resolvedPolicy
        )
    }

    public static func codeOnly(_ code: String, source: RegionCatalogSource = .custom) -> RegionSelection {
        RegionSelection(
            salesRegion: nil,
            standaloneRegionCode: RegionPreset(
                id: "code.\(code)",
                source: source,
                countryCode: "",
                title: code,
                code: code,
                salesInfo: ""
            )
        )
    }
}

public struct ModelPreset: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    public let value: String

    public init(id: String, title: String, value: String) {
        self.id = id
        self.title = title
        self.value = value
    }

    public static let all: [ModelPreset] = [
        .init(id: "keep", title: "Keep Current", value: ""),
        .init(id: "A3472", title: "A3472 — 18 Pro · United States", value: "A3472"),
        .init(id: "A3713", title: "A3713 — 18 Pro · Canada / Japan", value: "A3713"),
        .init(id: "A3714", title: "A3714 — 18 Pro · Other regions", value: "A3714"),
        .init(id: "A3715", title: "A3715 — 18 Pro · China mainland", value: "A3715"),
        .init(id: "A3473", title: "A3473 — 18 Pro Max · United States", value: "A3473"),
        .init(id: "A3716", title: "A3716 — 18 Pro Max · Canada / Japan", value: "A3716"),
        .init(id: "A3717", title: "A3717 — 18 Pro Max · Other regions", value: "A3717"),
        .init(id: "A3718", title: "A3718 — 18 Pro Max · China mainland", value: "A3718"),
        .init(id: "A3260", title: "A3260 — Air · United States / Canada", value: "A3260"),
        .init(id: "A3516", title: "A3516 — Air · Japan", value: "A3516"),
        .init(id: "A3517", title: "A3517 — Air · Other regions", value: "A3517"),
        .init(id: "A3518", title: "A3518 — Air · China mainland", value: "A3518")
    ]
}

public struct CapabilityDescriptor: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let category: CapabilityCategory
    public let title: String
    public let detail: String
    public let keys: [String]
    public let caution: Bool
    public let customValues: [String: PlistTypedValue]
    public let availableChoices: [PresetChoice]
    public let requiresEnableConfirmation: Bool
    public let activation: ActivationRequirement

    public init(
        id: String,
        category: CapabilityCategory,
        title: String,
        detail: String,
        keys: [String],
        caution: Bool = false,
        customValues: [String: PlistTypedValue] = [:],
        availableChoices: [PresetChoice] = PresetChoice.allCases,
        requiresEnableConfirmation: Bool = false,
        activation: ActivationRequirement = .respring
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.detail = detail
        self.keys = keys
        self.caution = caution
        self.customValues = customValues
        self.availableChoices = availableChoices
        self.requiresEnableConfirmation = requiresEnableConfirmation
        self.activation = activation
    }

    public func enabledValue(for key: String) -> PlistTypedValue {
        if let custom = customValues[key] {
            return custom
        }
        if id == "ipadApps" {
            return (try? PlistTypedValue.array([NSNumber(value: 1), NSNumber(value: 2)])) ?? .integer(1)
        }
        return .integer(1)
    }

    public static let all: [CapabilityDescriptor] = [
        .init(id: "dynamicIsland", category: .display, title: "Dynamic Island", detail: "Enable the alternate Dynamic Island capability.", keys: [GestaltKeys.dynamicIslandCapability]),
        .init(id: "aod", category: .display, title: "Always-On Display", detail: "Display behavior depends on the panel. May increase power use and burn-in risk.", keys: ["2OOJf1VhaM7NxfRok3HbWQ", "j8/Omm6s1lsmTDFsXjsBfA"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "aodVibrancy", category: .display, title: "AOD Vibrancy", detail: "Adjust Always-On rendering capabilities.", keys: ["ykpu7qyhqFweVMKtxNylWA"]),
        .init(id: "aodHighLuminance", category: .display, title: "High-Luminance Always-On Display", detail: "Allow Always-On Display to reach a higher brightness level.", keys: ["7brdL5xrEUWnlF9C0kdg5A"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "aodFlipbook", category: .display, title: "Always-On Display Flipbook", detail: "Enable AOD flipbook widgets on the Lock Screen.", keys: ["aoJSd/MXk7M40NgXTM6x+g"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "aodFlipbookCount", category: .display, title: "AOD Flipbook Count", detail: "Set how many AOD flipbook entries are allowed.", keys: ["qqrspu7CpuPdZwSDxNY+Fg"], caution: true, customValues: ["qqrspu7CpuPdZwSDxNY+Fg": .integer(3)], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "parallax", category: .display, title: "Disable Wallpaper Parallax", detail: "Stop the wallpaper from moving with device motion.", keys: ["UIParallaxCapability"], customValues: ["UIParallaxCapability": .integer(0)]),
        .init(id: "hdrPhotoDisplay", category: .display, title: "HDR Photo Display", detail: "Enable true HDR rendering for photos.", keys: ["a1r7npIrhXsZ7SmKRKC1eA"]),
        .init(id: "pwm", category: .display, title: "Pulse Width Modulation", detail: "Advertise PWM display support.", keys: ["6IejgN+1Fmu5/QrZFOIeNw"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "displayPort", category: .display, title: "DisplayPort Output", detail: "Advertise DisplayPort output support.", keys: ["CoWnN4xo783YGn4wLrUatA"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "liquidGlass", category: .display, title: "Liquid Glass Low-Power Rendering", detail: "Use the low-performance rendering capability on iOS 26 and later.", keys: ["SAGvsp6O6kAQ4fEfDJpC4Q"]),
        .init(id: "bootChime", category: .device, title: "Boot & Shutdown Chime", detail: "Expose the startup and shutdown sound capability.", keys: ["QHxt+hGLaBPbQJbXiUJX3w"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "chargeLimit", category: .device, title: "Charge Limit", detail: "Show charging limit settings.", keys: ["37NVydb//GP/GrhuTN+exg"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "tapToWake", category: .device, title: "Tap to Wake", detail: "Expose tap-to-wake on devices where it is hidden.", keys: ["yZf3GTRMGTuwSV/lD7Cagw"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "cameraControl", category: .device, title: "Camera Control", detail: "Show Camera Control settings.", keys: ["CwvKxM2cEogD3p+HYgaW0Q", "oOV1jhJbdV3AddkcCg0AEA"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "actionButton", category: .device, title: "Action Button", detail: "Show the Action Button settings page.", keys: ["cT44WE1EohiwRzhsZ8xEsw"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "collisionSOS", category: .device, title: "Collision SOS", detail: "Show collision detection in Emergency SOS settings.", keys: ["HCzWusHQwZDea6nNhaKndw"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "audioMix", category: .device, title: "Audio Mix", detail: "Enable the audio mix capability for supported media.", keys: ["aVL5GE3tx0LSCI/ErfrJGA"]),
        .init(id: "spatialFaceTimeAudio", category: .device, title: "Spatial FaceTime Audio", detail: "Enable spatial audio playback for FaceTime.", keys: ["/EVOCjM/Nmb2roP5ebtEFA"]),
        .init(id: "pencil", category: .ipad, title: "Apple Pencil", detail: "Expose Apple Pencil settings.", keys: ["yhHcB0iH0d1XzPO/CFd3ow"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "stageManager", category: .ipad, title: "Stage Manager", detail: "Expose Stage Manager support.", keys: ["qeaj75wk3HF4DwQ8qbIi7g"], caution: true),
        .init(id: "ipadApps", category: .ipad, title: "iPad App Compatibility", detail: "Allow iPad app compatibility types on iPhone.", keys: ["9MZ5AdH43csAUajl/dU+IQ"]),
        .init(id: "ai", category: .intelligence, title: "Apple Intelligence Capability", detail: "Set the generative models capability.", keys: ["A62OafQ85EJAiiqKn4agtg"], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "siriAIMode", category: .intelligence, title: "Siri AI Mode", detail: "Set SiriMode to 2 without spoofing hardware.", keys: [GestaltKeys.siriMode], caution: true, customValues: [GestaltKeys.siriMode: .integer(2)], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "siriOnDevice", category: .intelligence, title: "On-Device Siri", detail: "Preserve device-specific Siri capability type.", keys: ["K/R1GfGfCkXvEhaPS2Vrng"], caution: true, availableChoices: [.keep, .disable, .removeAdded], activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "audioIntelligence", category: .intelligence, title: "Audio Intelligence", detail: "Advertise the iOS 27 audio intelligence capability.", keys: ["rb2tKZxlj0Gm2tBmUQSLqQ"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "personalTranslator", category: .intelligence, title: "Personal Translator", detail: "Advertise the personal translator capability.", keys: ["M1n2sAqf33NAOgZRGxQYBA"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "photosCleanUp", category: .intelligence, title: "Photos Clean Up", detail: "Advertise the photos inpainting (Clean Up) capability.", keys: ["XNCjqOupLM/S8fNyxRNQTA"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "handwritingSynthesis", category: .intelligence, title: "Handwriting Synthesis", detail: "Advertise the handwriting synthesis model capability.", keys: ["YgYIIViDt1kgzyIsIV61vA"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "alwaysListeningSiri", category: .intelligence, title: "Always-Listening Hey Siri", detail: "Advertise always-listening Hey Siri support.", keys: ["TusANsf9Lfe3P/9fIXXSrQ"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "internal", category: .advanced, title: "Apple Internal Features", detail: "Expose internal menus.", keys: ["EqrsVvjcYDdxHBiQmGhAWw"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "storage", category: .advanced, title: "Internal Build", detail: "Changes the system-wide InternalBuild flag.", keys: ["LBJfwOEzExRxzlAnSuI7eg"], caution: true, requiresEnableConfirmation: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "srd", category: .advanced, title: "Security Research Device", detail: "Change the SRD capability flag.", keys: ["XYlJKKkj2hztRP1NWWnhlw"], caution: true, activation: .rebootRequired(forbidsRespring: false)),
        .init(id: "internalSettings", category: .advanced, title: "Internal Settings Bundle", detail: "Expose Apple's internal settings bundle.", keys: ["Oji6HRoPi7rH7HPdWVakuw"], caution: true, activation: .rebootRequired(forbidsRespring: false))
    ]

    public static func descriptor(id: String) -> CapabilityDescriptor? {
        all.first { $0.id == id }
    }
}

public enum GestaltFieldOperation: Codable, Sendable, Equatable, Hashable {
    case set(PlistTypedValue)
    case remove
}

/// Unified patch combining MobileGestalt capability presets, Dynamic Island subtype,
/// model name 3-key linkage, model number, region selection, CacheData flags, and raw key edits.
public struct CapabilityPatch: Codable, Sendable, Equatable, Hashable {
    public var capabilityChoices: [String: PresetChoice]
    public var dynamicIslandSubtype: DynamicIslandSubtype
    public var modelName: String?
    public var modelNumberPresetID: String?
    public var region: RegionSelection?
    public var cacheOptionChoice: CacheOptionChoice
    public var wapiChoice: WAPIChoice
    public var rawFieldOperations: [String: GestaltFieldOperation]
    public var confirmedInternalBuildEnable: Bool
    /// Keys restored to recorded originals (0.3.10 picker
    /// first option 恢复原值 for region / Dynamic Island).
    public var restoreOriginalKeys: Set<String>

    public init(
        capabilityChoices: [String: PresetChoice] = [:],
        dynamicIslandSubtype: DynamicIslandSubtype = .keep,
        modelName: String? = nil,
        modelNumberPresetID: String? = nil,
        region: RegionSelection? = nil,
        cacheOptionChoice: CacheOptionChoice = .keep,
        wapiChoice: WAPIChoice = .keep,
        rawFieldOperations: [String: GestaltFieldOperation] = [:],
        confirmedInternalBuildEnable: Bool = false,
        restoreOriginalKeys: Set<String> = []
    ) {
        self.capabilityChoices = capabilityChoices
        self.dynamicIslandSubtype = dynamicIslandSubtype
        self.modelName = modelName
        self.modelNumberPresetID = modelNumberPresetID
        self.region = region
        self.cacheOptionChoice = cacheOptionChoice
        self.wapiChoice = wapiChoice
        self.rawFieldOperations = rawFieldOperations
        self.confirmedInternalBuildEnable = confirmedInternalBuildEnable
        self.restoreOriginalKeys = restoreOriginalKeys
    }

    public var isEmpty: Bool {
        capabilityChoices.values.allSatisfy { $0 == .keep }
            && dynamicIslandSubtype == .keep
            && modelName == nil
            && (modelNumberPresetID == nil || modelNumberPresetID == "keep")
            && region == nil
            && cacheOptionChoice == .keep
            && wapiChoice == .keep
            && rawFieldOperations.isEmpty
            && restoreOriginalKeys.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case capabilityChoices, dynamicIslandSubtype, modelName
        case modelNumberPresetID, region, cacheOptionChoice, wapiChoice
        case rawFieldOperations, confirmedInternalBuildEnable
        case restoreOriginalKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capabilityChoices = try c.decode([String: PresetChoice].self, forKey: .capabilityChoices)
        dynamicIslandSubtype = try c.decode(DynamicIslandSubtype.self, forKey: .dynamicIslandSubtype)
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
        modelNumberPresetID = try c.decodeIfPresent(String.self, forKey: .modelNumberPresetID)
        region = try c.decodeIfPresent(RegionSelection.self, forKey: .region)
        cacheOptionChoice = try c.decode(CacheOptionChoice.self, forKey: .cacheOptionChoice)
        wapiChoice = try c.decode(WAPIChoice.self, forKey: .wapiChoice)
        rawFieldOperations = try c.decode([String: GestaltFieldOperation].self, forKey: .rawFieldOperations)
        confirmedInternalBuildEnable = try c.decode(Bool.self, forKey: .confirmedInternalBuildEnable)
        // Added in 0.3.10; older encoded patches decode as empty.
        restoreOriginalKeys = try c.decodeIfPresent(Set<String>.self, forKey: .restoreOriginalKeys) ?? []
    }

    public var originallyAbsentRemovalKeys: Set<String> {
        var keys = Set<String>()
        for (capabilityID, choice) in capabilityChoices where choice == .removeAdded {
            if let descriptor = CapabilityDescriptor.descriptor(id: capabilityID) {
                keys.formUnion(descriptor.keys)
            }
        }
        return keys
    }
}

public struct GestaltFieldDiff: Sendable, Equatable, Hashable {
    public let key: String
    public let before: OriginalPlistEntry
    public let after: OriginalPlistEntry

    public init(key: String, before: OriginalPlistEntry, after: OriginalPlistEntry) {
        self.key = key
        self.before = before
        self.after = after
    }
}

public struct GestaltBackupRecord: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let date: Date
    public let reason: String
    public let source: GestaltDocumentSource
    public let deviceID: String
    public let byteCount: Int
    public let sha256: String?

    public var filename: String { id.uuidString + ".plist" }

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        reason: String,
        source: GestaltDocumentSource,
        deviceID: String,
        byteCount: Int,
        sha256: String?
    ) {
        self.id = id
        self.date = date
        self.reason = reason
        self.source = source
        self.deviceID = deviceID
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public struct GestaltOriginalValues: Codable, Sendable, Equatable, Hashable {
    public var fields: [String: OriginalPlistEntry]
    public var cachedOptions: CachedOptionsOriginal?
    public var wapi: WAPIOriginal?
    public var unavailableCacheOriginals: [String: Set<String>]

    public init(
        fields: [String: OriginalPlistEntry] = [:],
        cachedOptions: CachedOptionsOriginal? = nil,
        wapi: WAPIOriginal? = nil,
        unavailableCacheOriginals: [String: Set<String>] = [:]
    ) {
        self.fields = fields
        self.cachedOptions = cachedOptions
        self.wapi = wapi
        self.unavailableCacheOriginals = unavailableCacheOriginals
    }
}

public struct GestaltDocumentSnapshot: Sendable, Equatable {
    public let data: Data
    public let source: GestaltDocumentSource
    public let name: String
    public let generation: GestaltCacheGeneration
    public let originals: [String: OriginalPlistEntry]
    public let cachedOptionsOriginal: CachedOptionsOriginal?
    public let wapiOriginal: WAPIOriginal?
    public let ownershipVerified: Bool
    public let commitReceipt: WriteReceipt?

    public init(
        data: Data,
        source: GestaltDocumentSource,
        name: String,
        generation: GestaltCacheGeneration,
        originals: [String: OriginalPlistEntry] = [:],
        cachedOptionsOriginal: CachedOptionsOriginal? = nil,
        wapiOriginal: WAPIOriginal? = nil,
        ownershipVerified: Bool = false,
        commitReceipt: WriteReceipt? = nil
    ) {
        self.data = data
        self.source = source
        self.name = name
        self.generation = generation
        self.originals = originals
        self.cachedOptionsOriginal = cachedOptionsOriginal
        self.wapiOriginal = wapiOriginal
        self.ownershipVerified = ownershipVerified
        self.commitReceipt = commitReceipt
    }
}

public protocol GestaltRepositoryProtocol: Sendable {
    func loadDevice() async throws -> GestaltDocumentSnapshot
    func loadLocal(data: Data, name: String) async throws -> GestaltDocumentSnapshot
    func backups() async throws -> [GestaltBackupRecord]
    func applyPatch(_ patch: CapabilityPatch, expected: GestaltDocumentSnapshot) async throws -> GestaltDocumentSnapshot
    func restoreBackup(_ record: GestaltBackupRecord, expected: GestaltDocumentSnapshot) async throws -> GestaltDocumentSnapshot
    func restoreOriginalKeys(_ keys: Set<String>, expected: GestaltDocumentSnapshot) async throws -> GestaltDocumentSnapshot
    func restoreHardwareIdentity(
        from record: GestaltBackupRecord,
        expected: GestaltDocumentSnapshot,
        physicalProduct: String,
        physicalBoard: String
    ) async throws -> GestaltDocumentSnapshot
}
