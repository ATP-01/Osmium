import Foundation
import Observation

// MARK: - Draft Models

public struct WalletDraft: Codable, Sendable, Equatable {
    public var textOverlayEnabled: Bool = false
    public var textPosition: String = "bottom" // top, center, bottom
    public var fontSize: Int = 110
    public var canvasScale: Double = 1.0
    public var rollingBackupLimit: Int = 8
    public init() {}
}

public struct StatusAppearanceDraft: Codable, Sendable, Equatable {
    public var primaryCarrier: String = ""
    public var secondaryCarrier: String = ""
    public var networkType: String = "default" // default, 5G, 5G+, LTE, WiFi, hidden
    public var signalBars: Int = 4
    public var batteryPercent: Double = 100
    public var hideAlarm: Bool = false
    public var hideBluetooth: Bool = false
    public var hideLocation: Bool = false
    public var hideVPN: Bool = false
    public var hideRotationLock: Bool = false
    public var glassBorderOpacity: Double = 0.05
    public var glassHighlightIntensity: Double = 0.10
    public var flatIconsEnabled: Bool = false
    public var badgeText: String = ""
    public init() {}
}

public struct HomeIconsDraft: Codable, Sendable, Equatable {
    public var sortMode: String = "nameAsc" // nameAsc, nameDesc, smart
    public var preserveFolders: Bool = true
    public var targetBundleID: String = ""
    public var customDisplayName: String = ""
    public var originalIconMode: String = "hideInPlace" // hideInPlace, keepLastPage
    public var aiProvider: String = "deepseek" // deepseek, openai, openrouter, gemini, custom
    public var requestTimeoutSeconds: Int = 150
    public init() {}
}

public struct WallpapersCarPlayDraft: Codable, Sendable, Equatable {
    public var videoLoopMode: String = "oneWay" // oneWay, boomerang
    public var maxClipSeconds: Int = 12 // 12, 30, 60
    public var carPlayPixelFormat: String = "bgra" // bgra, rgba
    public var carPlayApplyScope: String = "both" // light, dark, both
    public init() {}
}

public struct AudioCaptureDraft: Codable, Sendable, Equatable {
    public var callRecordingToneMode: String = "original" // original, muted
    public var lockAfterWrite: Bool = false
    public var autoKeepOriginalBackup: Bool = true
    public init() {}
}

public struct LaunchKeypadsDraft: Codable, Sendable, Equatable {
    public var dialerButtonSize: String = "original" // original, 150, 205, 225
    public var circularMask: Bool = true
    public init() {}
}

public struct AppDirectoryDraft: Codable, Sendable, Equatable {
    public var sortBy: String = "sizeDesc" // sizeDesc, nameAsc
    public var sourceFilter: String = "all" // all, native, liveContainer
    public var storeIconLookup: Bool = false
    public init() {}
}

public struct DataBackupDraft: Codable, Sendable, Equatable {
    public var restoreMode: String = "keepExtra" // keepExtra, exact
    public var backupBeforeClear: Bool = true
    public var defaultNote: String = ""
    public init() {}
}

public struct CleanerDraft: Codable, Sendable, Equatable {
    public var includeAppCaches: Bool = true
    public var includeTempDirs: Bool = true
    public var includeCrashLogs: Bool = false
    public var autoSelectThresholdMB: Int = 50 // 0 (manual), 50, 100
    public init() {}
}

public struct MobileGestaltDraft: Codable, Sendable, Equatable {
    public var regionPreset: String = "default" // default, hkZA, hkZP, sgZA, usLL, jpJ, cnCH
    public var dynamicIslandLayout: String = "default" // default, compact, standard, wide
    public var alwaysOnDisplay: Bool = false
    public var chargeLimitControl: Bool = false
    public var actionButtonEnabled: Bool = false
    public var appleIntelligenceFlag: Bool = false
    public var stageManagerEnabled: Bool = false
    public var internalSettingsMenu: Bool = false
    public init() {}
}

public struct SystemTweaksDraft: Codable, Sendable, Equatable {
    public var airdropPolicy: String = "default" // default, everyonePersistent
    public var watchPairingLimit: Int = 37
    public var supervisedEnabled: Bool = false
    public var lockScreenFootnote: String = ""
    public var statusBarSeconds: Bool = false
    public var stayAwakeWhileCharging: Bool = false
    public var hideBackTapBanner: Bool = false
    public var metalHUDEnabled: Bool = false
    public init() {}
}

public struct CameraDraft: Codable, Sendable, Equatable {
    public var gridAndLevel: Bool = true
    public var liveHistogram: Bool = false
    public var macroControl: Bool = false
    public var singleShotTimer: Bool = false
    public var preserveSettings: Bool = true
    public var frontPiP: Bool = false
    public var silentShutter: Bool = false
    public var c2paCredentials: Bool = false
    public init() {}
}

public struct SystemAccessDraft: Codable, Sendable, Equatable {
    public var backendStrategy: String = "auto" // auto, hotd0g, splork, worseQuery
    public init() {}
}

public struct ShortcutsShareDraft: Codable, Sendable, Equatable {
    public var allowShortcutRead: Bool = false
    public var allowShortcutWrite: Bool = false
    public var allowShortcutDelete: Bool = false
    public init() {}
}

public struct AllModuleDrafts: Codable, Sendable, Equatable {
    public var wallet = WalletDraft()
    public var statusAppearance = StatusAppearanceDraft()
    public var homeIcons = HomeIconsDraft()
    public var wallpapersCarPlay = WallpapersCarPlayDraft()
    public var audioCapture = AudioCaptureDraft()
    public var launchKeypads = LaunchKeypadsDraft()
    public var appDirectory = AppDirectoryDraft()
    public var dataBackup = DataBackupDraft()
    public var cleaner = CleanerDraft()
    public var mobileGestalt = MobileGestaltDraft()
    public var systemTweaks = SystemTweaksDraft()
    public var camera = CameraDraft()
    public var systemAccess = SystemAccessDraft()
    public var shortcutsShare = ShortcutsShareDraft()

    public init() {}
}

// MARK: - Store

@MainActor
@Observable
public final class ModuleDraftStore {
    private let fileURL: URL

    public var drafts: AllModuleDrafts {
        didSet {
            if drafts != oldValue {
                persist()
            }
        }
    }

    public init(paths: StoragePaths) {
        self.fileURL = paths.stateDirectory.appendingPathComponent("module-drafts.json", isDirectory: false)
        self.drafts = Self.load(from: fileURL)
    }

    private static func load(from url: URL) -> AllModuleDrafts {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? AtomicFileIO.makeDecoder().decode(AllModuleDrafts.self, from: data)
        else {
            return AllModuleDrafts()
        }
        return decoded
    }

    private func persist() {
        guard let data = try? AtomicFileIO.makeEncoder().encode(drafts) else { return }
        try? AtomicFileIO.writeAtomically(data, to: fileURL)
    }
}
