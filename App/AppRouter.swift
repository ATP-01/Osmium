import Foundation
import Observation
import SwiftUI

public enum AppTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case personalization
    case toolbox
    case settings

    public var id: String { rawValue }

    public var titleKey: LocalizedStringKey {
        switch self {
        case .home: return "tab.home"
        case .personalization: return "tab.personalization"
        case .toolbox: return "tab.toolbox"
        case .settings: return "tab.settings"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "house"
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
    case installedApps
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
    public var personalizationPath: [AppRoute] = []
    public var toolboxPath: [AppRoute] = []
    public var settingsPath: [AppRoute] = []

    public init() {}

    /// Per-editor veto tokens: one editor disappearing (tab switch)
    /// must not clear another dirty editor's veto in the same tab,
    /// and a dirty editor hidden by a tab switch keeps its veto
    /// until it is clean or its route leaves the stack (stage 13).
    public var dirtyEditorTokens: [AppTab: Set<UUID>] = [:]
    public var dirtyEditorTabs: Set<AppTab> {
        Set(dirtyEditorTokens.filter { !$0.value.isEmpty }.keys)
    }
    /// Set when a stack replacement is refused by the dirty veto,
    /// so the tap explains itself instead of doing nothing.
    public var navigationRefusal: String?

    /// Editor models outlive view identity: sidebar/tab switches and
    /// size-class changes tear down @State, which must not destroy
    /// memory-only drafts. Keyed by tab+route; released when the
    /// editor disappears clean (stage 13).
    private struct EditorCacheKey: Hashable {
        let tab: AppTab
        let route: AppRoute
    }
    @ObservationIgnored
    private var editorModels: [EditorCacheKey: FileViewerModel] = [:]

    public func editorModel(
        tab: AppTab, route: AppRoute, make: () -> FileViewerModel
    ) -> FileViewerModel {
        let key = EditorCacheKey(tab: tab, route: route)
        if let cached = editorModels[key] { return cached }
        let created = make()
        editorModels[key] = created
        return created
    }

    /// Re-adopt a live editor model (clean onDisappear released it
    /// while @State kept it; later edits must stay cached, stage 17).
    public func adoptEditorModel(tab: AppTab, route: AppRoute, model: FileViewerModel) {
        editorModels[EditorCacheKey(tab: tab, route: route)] = model
    }

    /// Route-aware veto for partial stack removals: blocked only
    /// when an editor actually being removed is dirty/applying.
    /// A clean editor stacked above a dirty one must still pop
    /// (stage 18); whole-stack replacement keeps the tab veto.
    public func removalBlocked(tab: AppTab, removedRoutes: ArraySlice<AppRoute>) -> Bool {
        removedRoutes.contains { route in
            guard Self.editorIdentity(route) != nil,
                let model = editorModels[EditorCacheKey(tab: tab, route: route)]
            else { return false }
            return model.handle.isDirty || model.handle.isApplying
        }
    }

    public func releaseEditorModel(tab: AppTab, route: AppRoute) {
        editorModels[EditorCacheKey(tab: tab, route: route)] = nil
    }

    public func path(for tab: AppTab) -> [AppRoute] {
        switch tab {
        case .home: return homePath
        case .personalization: return personalizationPath
        case .toolbox: return toolboxPath
        case .settings: return settingsPath
        }
    }

    private func pruneEditorModels(tab: AppTab) {
        let live = Set(path(for: tab))
        editorModels = editorModels.filter { key, model in
            key.tab != tab || live.contains(key.route)
                || model.handle.isDirty || model.handle.isApplying
        }
    }

    public func popToRoot(tab: AppTab) {
        guard !dirtyEditorTabs.contains(tab) else {
            navigationRefusal = NSLocalizedString(
                "editor.dirty_navigation_blocked", comment: "")
            return
        }
        switch tab {
        case .home:
            homePath.removeAll()
        case .personalization:
            personalizationPath.removeAll()
        case .toolbox:
            toolboxPath.removeAll()
        case .settings:
            settingsPath.removeAll()
        }
        pruneEditorModels(tab: tab)
    }

    public func push(_ route: AppRoute, in tab: AppTab? = nil) {
        // Direct pushes of editor routes (browser/inspector links)
        // get the same uniqueness/veto treatment (stage 16).
        if Self.editorIdentity(route) != nil {
            pushEditorRoute(route, in: tab ?? selectedTab)
            return
        }
        let targetTab = tab ?? selectedTab
        selectedTab = targetTab
        // Double-tap must not stack identical routes (two editors
        // for one file; Close then appears to do nothing).
        guard path(for: targetTab).last != route else { return }
        switch targetTab {
        case .home:
            homePath.append(route)
        case .personalization:
            personalizationPath.append(route)
        case .toolbox:
            toolboxPath.append(route)
        case .settings:
            settingsPath.append(route)
        }
    }

    /// Pop a specific tab's stack only if `route` is still on top:
    /// async close paths must not pop whichever tab/route happens
    /// to be current when they finish (stage 9).
    public func pop(in tab: AppTab, ifTop route: AppRoute) {
        switch tab {
        case .home:
            if homePath.last == route { homePath.removeLast() }
        case .personalization:
            if personalizationPath.last == route { personalizationPath.removeLast() }
        case .toolbox:
            if toolboxPath.last == route { toolboxPath.removeLast() }
        case .settings:
            if settingsPath.last == route { settingsPath.removeLast() }
        }
    }

    public func navigateToDirectory(_ relativePath: String) {
        guard !dirtyEditorTabs.contains(.home) else {
            selectedTab = .home
            navigationRefusal = NSLocalizedString(
                "editor.dirty_navigation_blocked", comment: "")
            return
        }
        // Files live on Home since 0.3.3; the locations list is the
        // Home root and the Documents browser sits above it.
        selectedTab = .home
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            homePath = [.fileDirectory(relativePath: "")]
            pruneEditorModels(tab: .home)
            return
        }
        let segments = trimmed.split(separator: "/").map(String.init)
        var builtPath: [AppRoute] = [.fileDirectory(relativePath: "")]
        var running = ""
        for segment in segments {
            running = running.isEmpty ? segment : "\(running)/\(segment)"
            builtPath.append(.fileDirectory(relativePath: running))
        }
        homePath = builtPath
        pruneEditorModels(tab: .home)
    }

    public func openDocumentFile(_ item: FileItem, in tab: AppTab? = nil) {
        if item.isDirectory {
            navigateToDirectory(item.relativePath)
        } else {
            // Files live on Home: opening from another tab must not
            // create a second editor model/draft for the same file
            // (stage 15).
            pushEditorRoute(
                .fileViewer(location: .documents(relativePath: item.relativePath), mode: .auto),
                in: tab ?? .home
            )
        }
    }

    /// Opens a real path in the viewer. An absolute path that is not inside Documents
    /// keeps its own root so an access failure is reported as-is.
    public func openFile(atPath path: String, mode: EditorOpenMode = .auto, in tab: AppTab? = nil) {
        pushEditorRoute(.fileViewer(location: .absolutePath(path), mode: mode), in: tab ?? .home)
    }

    /// Editor routes are unique per tab stack: reopening a file
    /// already open pops back to its existing editor (draft and
    /// all) instead of stacking a divergent second draft. Popping
    /// past other routes is refused while any editor in the tab is
    /// dirty, same as stack replacement.
    /// Canonical editor identity across route spellings:
    /// .fileEditor(rel) and .fileViewer(.documents(rel), any mode)
    /// are the same file and must never stack two drafts.
    private static func editorIdentity(_ route: AppRoute) -> String? {
        switch route {
        case .fileEditor(let relativePath):
            return "doc:" + relativePath.trimmingCharacters(
                in: CharacterSet(charactersIn: "/"))
        case .fileViewer(let location, _):
            switch location {
            case .documents(let relativePath):
                return "doc:" + relativePath.trimmingCharacters(
                    in: CharacterSet(charactersIn: "/"))
            case .absolutePath(let path):
                var canonical = (path as NSString).standardizingPath
                if canonical == "/var" || canonical.hasPrefix("/var/") {
                    canonical = "/private" + canonical
                }
                // Absolute path inside Documents is the same file
                // as its doc: spelling (stage 19): one draft only.
                if let docs = FileManager.default.urls(
                    for: .documentDirectory, in: .userDomainMask).first {
                    var docsPath = (docs.path as NSString).standardizingPath
                    if docsPath == "/var" || docsPath.hasPrefix("/var/") {
                        docsPath = "/private" + docsPath
                    }
                    if canonical == docsPath {
                        return "doc:"
                    }
                    if canonical.hasPrefix(docsPath + "/") {
                        return "doc:" + String(canonical.dropFirst(docsPath.count + 1))
                    }
                }
                return "abs:" + canonical
            }
        default:
            return nil
        }
    }

    private func pushEditorRoute(_ route: AppRoute, in tab: AppTab) {
        let current = path(for: tab)
        let identity = Self.editorIdentity(route)
        if let index = current.firstIndex(where: {
            $0 == route || (identity != nil && Self.editorIdentity($0) == identity)
        }) {
            selectedTab = tab
            guard index == current.count - 1 else {
                guard !removalBlocked(
                    tab: tab, removedRoutes: current[(index + 1)...]) else {
                    navigationRefusal = NSLocalizedString(
                        "editor.dirty_navigation_blocked", comment: "")
                    return
                }
                truncatePath(tab: tab, to: index + 1)
                pruneEditorModels(tab: tab)
                return
            }
            return
        }
        // Append directly: push() would re-enter pushEditorRoute.
        selectedTab = tab
        guard path(for: tab).last != route else { return }
        switch tab {
        case .home: homePath.append(route)
        case .personalization: personalizationPath.append(route)
        case .toolbox: toolboxPath.append(route)
        case .settings: settingsPath.append(route)
        }
    }

    private func truncatePath(tab: AppTab, to count: Int) {
        switch tab {
        case .home: homePath = Array(homePath.prefix(count))
        case .personalization: personalizationPath = Array(personalizationPath.prefix(count))
        case .toolbox: toolboxPath = Array(toolboxPath.prefix(count))
        case .settings: settingsPath = Array(settingsPath.prefix(count))
        }
    }
}
