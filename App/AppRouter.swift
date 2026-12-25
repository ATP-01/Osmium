import Foundation
import Observation
import SwiftUI

public enum AppTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case files
    case personalization
    case toolbox
    case settings

    public var id: String { rawValue }

    public var titleKey: LocalizedStringKey {
        switch self {
        case .home: return "tab.home"
        case .files: return "tab.files"
        case .personalization: return "tab.personalization"
        case .toolbox: return "tab.toolbox"
        case .settings: return "tab.settings"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "house"
        case .files: return "folder"
        case .personalization: return "sparkles"
        case .toolbox: return "wrench.and.screwdriver"
        case .settings: return "gearshape"
        }
    }
}

public enum ModuleDestination: String, CaseIterable, Hashable, Sendable {
    // Personalization
    case wallet
    case statusAppearance
    case homeIcons
    case wallpapersCarPlay
    case audioCapture
    case launchKeypads

    // Toolbox
    case appDirectory
    case dataBackup
    case cleaner
    case storageAnalysis
    case mobileGestalt
    case systemTweaks
    case camera

    // Settings
    case systemAccess
    case pairingDiagnostics
    case shortcutsShare
    case themeLibrary
    case configTransfer
}

public enum AppRoute: Hashable, Sendable {
    case fileDirectory(relativePath: String)
    case fileEditor(relativePath: String)
    case fileInspector(relativePath: String)
    case writeValidationWorkspace
    case writeValidationFile(relativePath: String)
    case taskCenter
    case taskDetail(taskID: UUID)
    case versionLibrary(assetID: String?)
    case versionDetail(versionID: UUID)
    case module(ModuleDestination)
}

@MainActor
@Observable
public final class AppRouter {
    public var selectedTab: AppTab = .home
    public var homePath: [AppRoute] = []
    public var filesPath: [AppRoute] = []
    public var personalizationPath: [AppRoute] = []
    public var toolboxPath: [AppRoute] = []
    public var settingsPath: [AppRoute] = []

    public init() {}

    public func popToRoot(tab: AppTab) {
        switch tab {
        case .home:
            homePath.removeAll()
        case .files:
            filesPath.removeAll()
        case .personalization:
            personalizationPath.removeAll()
        case .toolbox:
            toolboxPath.removeAll()
        case .settings:
            settingsPath.removeAll()
        }
    }

    public func push(_ route: AppRoute, in tab: AppTab? = nil) {
        let targetTab = tab ?? selectedTab
        selectedTab = targetTab
        switch targetTab {
        case .home:
            homePath.append(route)
        case .files:
            filesPath.append(route)
        case .personalization:
            personalizationPath.append(route)
        case .toolbox:
            toolboxPath.append(route)
        case .settings:
            settingsPath.append(route)
        }
    }

    public func navigateToDirectory(_ relativePath: String) {
        selectedTab = .files
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            filesPath.removeAll()
            return
        }
        let segments = trimmed.split(separator: "/").map(String.init)
        var builtPath: [AppRoute] = []
        var running = ""
        for segment in segments {
            running = running.isEmpty ? segment : "\(running)/\(segment)"
            builtPath.append(.fileDirectory(relativePath: running))
        }
        filesPath = builtPath
    }

    public func openFilesRoot() {
        selectedTab = .files
        filesPath.removeAll()
    }

    public func openDocumentFile(_ item: FileItem, in tab: AppTab? = nil) {
        if item.isDirectory {
            navigateToDirectory(item.relativePath)
        } else if item.isLikelyTextFile {
            push(.fileEditor(relativePath: item.relativePath), in: tab)
        } else {
            push(.fileInspector(relativePath: item.relativePath), in: tab)
        }
    }

    public func openWriteValidation(from tab: AppTab? = nil) {
        push(.writeValidationWorkspace, in: tab)
    }
}
