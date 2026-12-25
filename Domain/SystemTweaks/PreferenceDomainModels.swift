// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (PlistStore.swift, SpringBoard.swift, AirDropTool.swift, WatchPairingTool.swift),
// GestaltX (SystemSettingsStore.swift), and Regitela (Supervised.swift).
import Foundation

public enum PreferenceDomain: String, CaseIterable, Codable, Sendable, Hashable {
    case springboard = "com.apple.springboard"
    case globalPreferences = ".GlobalPreferences"
    case uiKit = "com.apple.UIKit"
    case camera = "com.apple.camera"
    case coreAnimation = "com.apple.coreanimation"
    case pasteboard = "com.apple.Pasteboard"
    case accessibility = "com.apple.Accessibility"
    case safari = "com.apple.mobilesafari"
    case softwareUpdateServices = "com.apple.softwareupdateservicesd"
    case mobileSoftwareUpdate = "com.apple.MobileSoftwareUpdate"
    case sharingd = "com.apple.sharingd"
    case nanoRegistry = "com.apple.NanoRegistry"
    case coreMotion = "com.apple.coremotion"
    case chronod = "com.apple.chronod"

    public var fileName: String { rawValue + ".plist" }

    public var defaultSystemPath: String {
        "/private/var/mobile/Library/Preferences/\(fileName)"
    }

    public var activation: ActivationRequirement {
        switch self {
        case .sharingd, .softwareUpdateServices, .mobileSoftwareUpdate, .accessibility:
            return .immediate
        case .camera:
            return .relaunchApp("Camera")
        case .safari:
            return .relaunchApp("Safari")
        case .springboard, .globalPreferences, .uiKit, .coreAnimation, .chronod:
            return .respring
        case .nanoRegistry, .pasteboard, .coreMotion:
            return .rebootDaemon
        }
    }

    public var darwinNotifications: [String] {
        switch self {
        case .sharingd:
            return ["com.apple.Sharing.prefsChanged"]
        case .softwareUpdateServices, .mobileSoftwareUpdate:
            return ["SUPreferencesChangedNotification", "SUPreferencesChangedNotificationAutoUpdate"]
        case .accessibility:
            return [
                "com.apple.accessibility.cache.ax",
                "com.apple.accessibility.cache.ast",
                "com.apple.accessibility.cache.back.tap.enabled"
            ]
        default:
            return []
        }
    }
}

public enum ConfigurationProfileTarget: String, CaseIterable, Codable, Sendable, Hashable {
    case sharedDeviceConfiguration
    case cloudConfigurationDetails

    public var relativePathFromVar: String {
        switch self {
        case .sharedDeviceConfiguration:
            return "containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles/SharedDeviceConfiguration.plist"
        case .cloudConfigurationDetails:
            return "containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles/CloudConfigurationDetails.plist"
        }
    }

    public var fileName: String {
        switch self {
        case .sharedDeviceConfiguration:
            return "SharedDeviceConfiguration.plist"
        case .cloudConfigurationDetails:
            return "CloudConfigurationDetails.plist"
        }
    }

    public var activation: ActivationRequirement {
        switch self {
        case .sharedDeviceConfiguration:
            return .respring
        case .cloudConfigurationDetails:
            return .relaunchApp("Settings")
        }
    }
}

public struct PreferenceTweakDescriptor: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let key: String
    public let domain: PreferenceDomain
    public let group: String
    public let title: String
    public let detail: String
    public let internalOnly: Bool
    /// Non-nil when toggling on writes a specific typed value (e.g., `false`, integer `1`, or dictionary).
    /// Nil means toggling on writes boolean `true`.
    public let onValue: PlistTypedValue?
    public let companionKeys: [String]
    public let companionDomains: [PreferenceDomain]
    public let minOSMajor: Int?
    public let maxIPhoneMajor: Int?

    public var id: String { "\(domain.rawValue):\(key)" }

    public init(
        key: String,
        domain: PreferenceDomain,
        group: String,
        title: String,
        detail: String,
        internalOnly: Bool = false,
        onValue: PlistTypedValue? = nil,
        companionKeys: [String] = [],
        companionDomains: [PreferenceDomain] = [],
        minOSMajor: Int? = nil,
        maxIPhoneMajor: Int? = nil
    ) {
        self.key = key
        self.domain = domain
        self.group = group
        self.title = title
        self.detail = detail
        self.internalOnly = internalOnly
        self.onValue = onValue
        self.companionKeys = companionKeys
        self.companionDomains = companionDomains
        self.minOSMajor = minOSMajor
        self.maxIPhoneMajor = maxIPhoneMajor
    }

    public var effectiveOnValue: PlistTypedValue {
        onValue ?? .boolean(true)
    }

    public func matches(in dictionary: [String: PlistTypedValue]) -> Bool {
        guard let current = dictionary[key] else {
            return false
        }
        if let expected = onValue {
            switch expected.kind {
            case .boolean:
                return current.boolValue == expected.boolValue
            case .integer:
                return (current.int64Value ?? 0) != 0
            default:
                return true
            }
        }
        return current.boolValue == true
    }

    public func targetDomains(in environment: DeviceEnvironment) -> [PreferenceDomain] {
        ([domain] + companionDomains).filter { environment.springboardDomainWritable || $0 != .springboard }
    }
}

public enum DeviceFilter {
    public static func matches(_ tweak: PreferenceTweakDescriptor, environment: DeviceEnvironment = .current) -> Bool {
        if let minOS = tweak.minOSMajor, environment.osMajor < minOS {
            return false
        }
        if let maxHW = tweak.maxIPhoneMajor, let hw = environment.iPhoneMajor, hw > maxHW {
            return false
        }
        return true
    }
}

public enum PreferenceCatalog {
    public static let groups: [String] = [
        "Status Bar", "Notifications", "Home Screen",
        "Dynamic Island", "Lock Screen", "Power", "Date & Time",
        "Display", "Safari", "Clipboard", "Accessibility",
        "Camera", "Camera Features",
        "Developer"
    ]

    private static let icuTimeWithSeconds: PlistTypedValue = {
        try! PlistTypedValue.dictionary(["1": "HH:mm:ss", "2": "HH:mm:ss"])
    }()

    public static let tweaks: [PreferenceTweakDescriptor] = [
        // Dynamic Island
        PreferenceTweakDescriptor(
            key: "SBAlwaysShowSystemApertureInSnapshots",
            domain: .springboard,
            group: "Dynamic Island",
            title: "Show Dynamic Island in screenshots",
            detail: "On a device with a Dynamic Island, screenshots keep showing it even with no Live Activity.",
            internalOnly: true
        ),
        PreferenceTweakDescriptor(
            key: "SBSuppressDynamicIslandCompletely",
            domain: .springboard,
            group: "Dynamic Island",
            title: "Hide the Dynamic Island UI",
            detail: "Suppresses the software Dynamic Island while using the device. The physical cutout stays.",
            internalOnly: true
        ),
        // Lock Screen
        PreferenceTweakDescriptor(
            key: "SBShowAuthenticationEngineeringUI",
            domain: .springboard,
            group: "Lock Screen",
            title: "Show authentication debug lines",
            detail: "Draws engineering indicators during Lock Screen authentication.",
            internalOnly: true
        ),
        PreferenceTweakDescriptor(
            key: "SBNeverBreadcrumb",
            domain: .springboard,
            group: "Lock Screen",
            title: "Hide the back-to-app breadcrumb",
            detail: "Removes the top-left back-to-app chip after following a link into another app."
        ),
        PreferenceTweakDescriptor(
            key: "SBShowSupervisionTextOnLockScreen",
            domain: .springboard,
            group: "Lock Screen",
            title: "Show supervision text on Lock Screen",
            detail: "Shows the device-supervision line on the Lock Screen."
        ),
        PreferenceTweakDescriptor(
            key: "SBDontLockAfterCrash",
            domain: .springboard,
            group: "Lock Screen",
            title: "Don't lock after a crash",
            detail: "Keeps the device unlocked after a SpringBoard crash instead of returning to the Lock Screen."
        ),
        // Power
        PreferenceTweakDescriptor(
            key: "SBHideACPower",
            domain: .springboard,
            group: "Power",
            title: "Hide the charging banner",
            detail: "Hides the on-screen charging notice. Charging itself is unchanged."
        ),
        PreferenceTweakDescriptor(
            key: "SBDontDimOrLockOnAC",
            domain: .springboard,
            group: "Power",
            title: "Stay awake while charging",
            detail: "Keeps the screen from auto-dimming and locking while connected to power."
        ),
        PreferenceTweakDescriptor(
            key: "SBHideLowPowerAlerts",
            domain: .springboard,
            group: "Power",
            title: "Hide low power alerts",
            detail: "Hides the low-battery prompts. It does not turn on Low Power Mode."
        ),
        // Date & Time
        PreferenceTweakDescriptor(
            key: "AppleICUTimeFormatStrings",
            domain: .globalPreferences,
            group: "Date & Time",
            title: "Show seconds in system time (HH:mm:ss)",
            detail: "Sets AppleICUTimeFormatStrings so system time displays seconds.",
            onValue: icuTimeWithSeconds
        ),
        // Status Bar
        PreferenceTweakDescriptor(
            key: "SBStatusBarSingleTapOpensControlCenter",
            domain: .globalPreferences,
            group: "Status Bar",
            title: "Single-tap status bar opens Control Center",
            detail: "Opens Control Center with a single tap on the status bar instead of swiping down.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "SBShowRSSI",
            domain: .globalPreferences,
            group: "Status Bar",
            title: "Show numeric signal RSSI (dBm)",
            detail: "Displays numeric cellular RSSI signal strength in the status bar.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "UIStatusBarShowBuildVersion",
            domain: .globalPreferences,
            group: "Status Bar",
            title: "Show build number in the status bar",
            detail: "Replaces the status-bar clock area with the system build number."
        ),
        PreferenceTweakDescriptor(
            key: "SBDisableClockIconSecondsHand",
            domain: .globalPreferences,
            group: "Status Bar",
            title: "Freeze the Clock icon second hand",
            detail: "Stops the live second hand on the Clock app icon.",
            companionDomains: [.springboard]
        ),
        // Notifications
        PreferenceTweakDescriptor(
            key: "SBSuppressNoSimAlert",
            domain: .globalPreferences,
            group: "Notifications",
            title: "Suppress No SIM Card Installed alert",
            detail: "Permanently hides the No SIM Card Installed popup on SIM-free devices.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "SBAllowNotificationsDuringScreenSharing",
            domain: .globalPreferences,
            group: "Notifications",
            title: "Allow notifications while screen sharing",
            detail: "Continues showing notification banners during screen recording or AirPlay mirroring.",
            companionDomains: [.springboard]
        ),
        // Home Screen
        PreferenceTweakDescriptor(
            key: "SBForceAllAppsToSupportLimitedResizing",
            domain: .globalPreferences,
            group: "Home Screen",
            title: "Force all apps to support window resizing",
            detail: "Allows every app to be resized in windowed multitasking.",
            companionDomains: [.springboard],
            minOSMajor: 26
        ),
        PreferenceTweakDescriptor(
            key: "SBDisableIconFlyInAnimation",
            domain: .globalPreferences,
            group: "Home Screen",
            title: "Skip unlock icon fly-in animation",
            detail: "Skips the Home Screen icon fly-in transition when unlocking or closing apps.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "SBDisableSnapshots",
            domain: .globalPreferences,
            group: "Home Screen",
            title: "Disable App Switcher snapshots",
            detail: "Stops SpringBoard from capturing app preview snapshots when leaving an app.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "SBDisableParallax",
            domain: .globalPreferences,
            group: "Home Screen",
            title: "Disable wallpaper & icon parallax",
            detail: "Turns off the tilt parallax motion effect on Home Screen icons and wallpaper.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "SBSuppressAppShortcutTruncation",
            domain: .globalPreferences,
            group: "Home Screen",
            title: "Don't truncate Quick Action titles",
            detail: "Shows full multi-word action titles when long-pressing Home Screen app icons.",
            companionDomains: [.springboard]
        ),
        PreferenceTweakDescriptor(
            key: "EnableWakeGestureHaptic",
            domain: .coreMotion,
            group: "Home Screen",
            title: "Haptic tap on Raise to Wake",
            detail: "Plays a subtle haptic tap whenever Raise to Wake turns on the screen."
        ),
        // Display
        PreferenceTweakDescriptor(
            key: "CAEnableExternalHighRefreshRateAndVRR",
            domain: .coreAnimation,
            group: "Display",
            title: "External display high refresh rate & VRR",
            detail: "Unlocks high refresh rate and Variable Refresh Rate (VRR) on external USB-C displays."
        ),
        // Safari
        PreferenceTweakDescriptor(
            key: "DebugUnlimitedTabsEnabled",
            domain: .safari,
            group: "Safari",
            title: "Unlimited Safari tabs",
            detail: "Removes Safari's 500-tab limit."
        ),
        PreferenceTweakDescriptor(
            key: "WBSAutoDarkModeEnabled",
            domain: .safari,
            group: "Safari",
            title: "Safari automatic dark mode for web pages",
            detail: "Enables Safari's built-in automatic dark appearance for light websites (iOS 27+).",
            minOSMajor: 27
        ),
        // Clipboard
        PreferenceTweakDescriptor(
            key: "UseContinuity",
            domain: .pasteboard,
            group: "Clipboard",
            title: "Disable Universal Clipboard only",
            detail: "Stops cross-device clipboard sync while keeping Handoff enabled.",
            onValue: .boolean(false)
        ),
        PreferenceTweakDescriptor(
            key: "AnnounceAllPastes",
            domain: .pasteboard,
            group: "Clipboard",
            title: "Announce all silent pastes",
            detail: "Forces the top paste banner even for silently allowed background reads."
        ),
        PreferenceTweakDescriptor(
            key: "PlaySoundOnPaste",
            domain: .pasteboard,
            group: "Clipboard",
            title: "Play sound on paste",
            detail: "Plays a system alert sound whenever an app reads or pastes from the clipboard."
        ),
        // Accessibility
        PreferenceTweakDescriptor(
            key: "AXSBackTapConfirmationBannerEnabled",
            domain: .accessibility,
            group: "Accessibility",
            title: "Hide Back Tap confirmation banner",
            detail: "Suppresses the top notification banner when triggering Back Tap.",
            onValue: .boolean(false)
        ),
        PreferenceTweakDescriptor(
            key: "AXSHapticMusicEnhancedPercussion",
            domain: .accessibility,
            group: "Accessibility",
            title: "Music Haptics enhanced percussion",
            detail: "Boosts drum and percussion tactile feedback in Music Haptics."
        ),
        PreferenceTweakDescriptor(
            key: "AXSHapticMusicEnhancedVocals",
            domain: .accessibility,
            group: "Accessibility",
            title: "Music Haptics enhanced vocals",
            detail: "Boosts vocal tactile feedback in Music Haptics."
        ),
        PreferenceTweakDescriptor(
            key: "AXSAssistiveTouchBubbleModeEnabled",
            domain: .accessibility,
            group: "Accessibility",
            title: "AssistiveTouch bubble mode",
            detail: "Enables the floating bubble interaction style for AssistiveTouch."
        ),
        // Camera (com.apple.camera.plist)
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceEnableHistogram",
            domain: .camera,
            group: "Camera",
            title: "Live histogram",
            detail: "Shows a real-time luminance/color histogram in the Camera viewfinder.",
            companionKeys: ["CAMFeatureDevelopmentEnableHistogram"]
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceEnableZoomPIP",
            domain: .camera,
            group: "Camera",
            title: "Telephoto zoom PIP",
            detail: "Shows a corner framing preview window when zoomed in."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceEnableCaptureIndicators",
            domain: .camera,
            group: "Camera",
            title: "Viewfinder pro indicators",
            detail: "Enables top-bar capture indicators in the Camera viewfinder.",
            companionKeys: ["CAMFeatureDevelopmentCaptureIndicatorsSupported"]
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceAlwaysShowExposureDurationIndicator",
            domain: .camera,
            group: "Camera",
            title: "Always show shutter speed",
            detail: "Keeps the live exposure duration visible in the viewfinder."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceAlwaysShowWhiteBalanceIndicator",
            domain: .camera,
            group: "Camera",
            title: "Always show white balance",
            detail: "Keeps the live white balance visible in the viewfinder."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceAlwaysShowLensApertureIndicator",
            domain: .camera,
            group: "Camera",
            title: "Always show lens aperture",
            detail: "Keeps the live physical aperture readout visible in the viewfinder."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceAlwaysShowLensPositionIndicator",
            domain: .camera,
            group: "Camera",
            title: "Always show focus distance",
            detail: "Keeps the live manual focus position indicator visible in the viewfinder."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceAlwaysShowFrontPIPIndicator",
            domain: .camera,
            group: "Camera",
            title: "Always show Dual Capture PIP indicator",
            detail: "Keeps the front camera PIP status indicator visible in the viewfinder."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceDisableBurstFromTimer",
            domain: .camera,
            group: "Camera",
            title: "Single shot on timer (no 10-burst)",
            detail: "Takes a single photo instead of a 10-photo burst when using the self-timer."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferencePreserveAllSettings",
            domain: .camera,
            group: "Camera",
            title: "Preserve all Camera settings",
            detail: "Remembers all Camera modes, controls, and parameters across launches."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceStarburstMitigation",
            domain: .camera,
            group: "Camera",
            title: "Night starburst mitigation",
            detail: "Reduces bright point-light starburst glare in night photos."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceProvenanceCaptureEnabled",
            domain: .camera,
            group: "Camera",
            title: "C2PA provenance capture",
            detail: "Embeds tamper-evident C2PA authenticity metadata into captured photos."
        ),
        PreferenceTweakDescriptor(
            key: "CAMUserPreferenceSolCamShowOrientationOverlay",
            domain: .camera,
            group: "Camera",
            title: "Orientation guide overlay",
            detail: "Shows the Camera orientation overlay guide."
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentDisableAudio",
            domain: .camera,
            group: "Camera",
            title: "Mute video recording audio",
            detail: "Disables audio capture when recording video in Camera."
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentUsePhoneAltLayout",
            domain: .camera,
            group: "Camera",
            title: "Alternate Camera UI layout",
            detail: "Uses the alternate iPhone layout in Camera."
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentFrontRearSimultaneousVideo",
            domain: .camera,
            group: "Camera",
            title: "Dual front & rear video",
            detail: "Enables simultaneous front and rear video recording in Camera.",
            companionKeys: [
                "CAMUserPreferenceEnableFrontRearSimultaneousVideo",
                "CAMUserPreferencePreserveFrontRearSimultaneousVideoEnabled"
            ]
        ),
        // Camera Features (gated by OS & iPhone hardware major)
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentAllowSuperWideTeleNightMode",
            domain: .camera,
            group: "Camera Features",
            title: "Ultra Wide & Telephoto Night mode",
            detail: "Enables Night mode on Ultra Wide and Telephoto lenses on older models.",
            maxIPhoneMajor: 12
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentAllowCinematicAudio",
            domain: .camera,
            group: "Camera Features",
            title: "Cinematic audio mixing",
            detail: "Enables Cinematic audio capture capability on older models.",
            maxIPhoneMajor: 16
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentAllowTrueVideo",
            domain: .camera,
            group: "Camera Features",
            title: "TrueVideo",
            detail: "Enables TrueVideo capture capability on older models.",
            maxIPhoneMajor: 16
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentAllowSmartFraming",
            domain: .camera,
            group: "Camera Features",
            title: "Smart Framing",
            detail: "Enables Center Stage / Smart Framing capability on older models.",
            minOSMajor: 26,
            maxIPhoneMajor: 17
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentAllowAutoSmartFraming",
            domain: .camera,
            group: "Camera Features",
            title: "Auto Smart Framing",
            detail: "Enables automatic Smart Framing adjustment on older models.",
            minOSMajor: 26,
            maxIPhoneMajor: 17
        ),
        PreferenceTweakDescriptor(
            key: "CAMFeatureDevelopmentPersonalPhotographerSupported",
            domain: .camera,
            group: "Camera Features",
            title: "Personal Photographer mode",
            detail: "Enables the iOS 27 Personal Photographer guided capture mode.",
            onValue: .integer(1),
            companionKeys: [
                "CAMFeatureDevelopmentPersonalPhotographerInVideoModeSupported",
                "CAMFeatureDevelopmentAlwaysShowPersonalPhotographerCaptureButton"
            ],
            minOSMajor: 27
        ),
        // Developer
        PreferenceTweakDescriptor(
            key: "showInternalWidgets",
            domain: .chronod,
            group: "Developer",
            title: "Show hidden internal system widgets",
            detail: "Unlocks internal system diagnostic widgets in the Home Screen widget gallery."
        ),
        PreferenceTweakDescriptor(
            key: "MetalForceHudEnabled",
            domain: .globalPreferences,
            group: "Developer",
            title: "Metal performance HUD",
            detail: "Forces the Metal performance overlay on apps that render with Metal."
        ),
        PreferenceTweakDescriptor(
            key: "AccessoryDeveloperEnabled",
            domain: .globalPreferences,
            group: "Developer",
            title: "Accessory developer mode",
            detail: "Enables the accessory developer options."
        )
    ]

    public static func availableTweaks(
        in environment: DeviceEnvironment = .current,
        domains: Set<PreferenceDomain>? = nil
    ) -> [PreferenceTweakDescriptor] {
        tweaks.filter { tweak in
            if !environment.springboardDomainWritable && tweak.domain == .springboard {
                return false
            }
            if let domains, !domains.contains(tweak.domain) {
                return false
            }
            return DeviceFilter.matches(tweak, environment: environment)
        }
    }

    public static func tweak(key: String, domain: PreferenceDomain? = nil) -> PreferenceTweakDescriptor? {
        tweaks.first { $0.key == key && (domain == nil || $0.domain == domain) }
    }
}

public enum PreferenceMutation: Codable, Sendable, Equatable, Hashable {
    case set(PlistTypedValue)
    case remove
}

public struct PreferenceDomainWriteResult: Sendable, Equatable {
    public let domain: PreferenceDomain
    public let receipt: WriteReceipt?
    public let activation: ActivationReport

    public init(domain: PreferenceDomain, receipt: WriteReceipt?, activation: ActivationReport) {
        self.domain = domain
        self.receipt = receipt
        self.activation = activation
    }
}

public struct AirDropPolicy: Codable, Sendable, Equatable, Hashable {
    public static let overrideKey = "OverrideTimeLimitEveryoneMode"
    public static let discoverableKey = "DiscoverableMode"

    public var unlimitedEveryone: Bool
    public var switchDiscoverableToEveryoneNow: Bool
    public var currentDiscoverableMode: String

    public init(
        unlimitedEveryone: Bool = false,
        switchDiscoverableToEveryoneNow: Bool = false,
        currentDiscoverableMode: String = ""
    ) {
        self.unlimitedEveryone = unlimitedEveryone
        self.switchDiscoverableToEveryoneNow = switchDiscoverableToEveryoneNow
        self.currentDiscoverableMode = currentDiscoverableMode
    }

    public func mutations() -> [String: PreferenceMutation] {
        var result: [String: PreferenceMutation] = [:]
        if unlimitedEveryone {
            result[Self.overrideKey] = .set(.boolean(true))
            if switchDiscoverableToEveryoneNow {
                result[Self.discoverableKey] = .set(.string("Everyone"))
            }
        } else {
            // Turning off override leaves DiscoverableMode untouched.
            result[Self.overrideKey] = .remove
        }
        return result
    }
}

public struct WatchPairingPolicy: Codable, Sendable, Equatable, Hashable {
    public static let maxVerKey = "maxPairingCompatibilityVersion"
    public static let minVerKey = "minPairingCompatibilityVersion"
    public static let minChipVerKey = "minPairingCompatibilityVersionWithChipID"
    public static let minQuickSwitchKey = "minQuickSwitchCompatibilityVersion"
    public static let eolChipIDsKey = "IOS_PAIRING_EOL_MIN_PAIRING_COMPATIBILITY_VERSION_CHIPIDS"

    public static let allowedMaxVersionRange: ClosedRange<Int> = 28...99
    public static let defaultMaxVersion: Int = 37
    public static let legacyGroupKeys: [String] = [minVerKey, minChipVerKey, minQuickSwitchKey, eolChipIDsKey]

    public var unlockNewerWatchOS: Bool
    public var maxVersion: Int
    public var unlockLegacyWatches: Bool

    public init(
        unlockNewerWatchOS: Bool = false,
        maxVersion: Int = defaultMaxVersion,
        unlockLegacyWatches: Bool = false
    ) {
        self.unlockNewerWatchOS = unlockNewerWatchOS
        self.maxVersion = maxVersion
        self.unlockLegacyWatches = unlockLegacyWatches
    }

    public func validatedMutations() throws -> [String: PreferenceMutation] {
        var result: [String: PreferenceMutation] = [:]
        if unlockNewerWatchOS {
            guard Self.allowedMaxVersionRange.contains(maxVersion) else {
                throw SystemTweaksError.invalidValue("Watch pairing maxVersion must be in \(Self.allowedMaxVersionRange).")
            }
            result[Self.maxVerKey] = .set(.integer(Int64(maxVersion)))
        } else {
            result[Self.maxVerKey] = .remove
        }

        if unlockLegacyWatches {
            result[Self.minVerKey] = .set(.integer(1))
            result[Self.minChipVerKey] = .set(.integer(1))
            result[Self.minQuickSwitchKey] = .set(.integer(1))
            result[Self.eolChipIDsKey] = .set(.string(""))
        } else {
            result[Self.minVerKey] = .remove
            result[Self.minChipVerKey] = .remove
            result[Self.minQuickSwitchKey] = .remove
            result[Self.eolChipIDsKey] = .remove
        }
        return result
    }
}

public struct LockScreenFootnotePolicy: Codable, Sendable, Equatable, Hashable {
    public static let key = "LockScreenFootnote"
    public static let maxLength = 256

    public let text: String?

    public init(text: String?) {
        self.text = text
    }

    public func validate() throws {
        guard let text else { return }
        guard text.count <= Self.maxLength, !text.contains(where: { $0.isNewline }) else {
            throw SystemTweaksError.invalidValue("Lock Screen footnote must be a single line of at most \(Self.maxLength) characters.")
        }
    }
}

public struct SupervisedPolicy: Codable, Sendable, Equatable, Hashable {
    public static let key = "IsSupervised"

    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }
}

public protocol PreferenceRepositoryProtocol: Sendable {
    func readDictionary(for domain: PreferenceDomain) async throws -> [String: PlistTypedValue]
    func write(
        domain: PreferenceDomain,
        mutations: [String: PreferenceMutation],
        note: String?
    ) async throws -> PreferenceDomainWriteResult
    func applyTweaks(
        _ desiredStates: [String: Bool],
        domains: Set<PreferenceDomain>,
        environment: DeviceEnvironment
    ) async throws -> [PreferenceDomainWriteResult]
    func restoreDomain(_ domain: PreferenceDomain) async throws -> PreferenceDomainWriteResult
    func hasOriginalSnapshot(for domain: PreferenceDomain) async -> Bool
}
