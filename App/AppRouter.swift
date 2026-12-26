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
    case privilegedDirectory(access: FileLocationAccess, path: String)
    case fileEditor(relativePath: String)
    case fileViewer(location: EditorFileLocation, mode: EditorOpenMode)
    case fileInspector(relativePath: String)
    case writeValidationWorkspace
    case writeValidationFile(relativePath: String)
    case taskCenter
    case systemLog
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

    public func popCurrent() {
        popToRootIfLast(tab: selectedTab)
    }

    private func popToRootIfLast(tab: AppTab) {
        switch tab {
        case .home:
            if !homePath.isEmpty { homePath.removeLast() }
        case .files:
            if !filesPath.isEmpty { filesPath.removeLast() }
        case .personalization:
            if !personalizationPath.isEmpty { personalizationPath.removeLast() }
        case .toolbox:
            if !toolboxPath.isEmpty { toolboxPath.removeLast() }
        case .settings:
            if !settingsPath.isEmpty { settingsPath.removeLast() }
        }
    }

    public func navigateToDirectory(_ relativePath: String) {
        selectedTab = .files
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            // The Files root is now the locations list; the Documents
            // browser root is a destination above it.
            filesPath = [.fileDirectory(relativePath: "")]
            return
        }
        let segments = trimmed.split(separator: "/").map(String.init)
        var builtPath: [AppRoute] = [.fileDirectory(relativePath: "")]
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
        } else {
            push(
                .fileViewer(location: .documents(relativePath: item.relativePath), mode: .auto),
                in: tab
            )
        }
    }

    /// Opens a real path in the viewer. An absolute path that is not inside Documents
    /// keeps its own root so an access failure is reported as-is.
    public func openFile(atPath path: String, mode: EditorOpenMode = .auto, in tab: AppTab? = nil) {
        push(.fileViewer(location: .absolutePath(path), mode: mode), in: tab)
    }

    public func openWriteValidation(from tab: AppTab? = nil) {
        push(.writeValidationWorkspace, in: tab)
    }
}
