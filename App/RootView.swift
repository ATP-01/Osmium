import SwiftUI

public struct RootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Bindable private var router: AppRouter
    @Bindable private var container: AppContainer

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    public var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                regularSplitLayout
            } else {
                compactTabLayout
            }
        }
        .task {
            await container.bootstrap()
        }
        .sheet(item: $container.selectedRecoveryJournal) { journal in
            RecoveryResolutionSheet(journal: journal, container: container)
        }
        .alert(
            "common.error",
            isPresented: Binding(
                get: { router.navigationRefusal != nil },
                set: { if !$0 { router.navigationRefusal = nil } }
            )
        ) {
            Button("common.done", role: .cancel) { router.navigationRefusal = nil }
        } message: {
            Text(router.navigationRefusal ?? "")
        }
    }

    private var compactTabLayout: some View {
        TabView(selection: tabSelectionBinding) {
            TabNavigationHost(
                tab: .home,
                path: $router.homePath,
                container: container,
                router: router
            )
            .tabItem {
                Label(AppTab.home.titleKey, systemImage: AppTab.home.systemImage)
            }
            .tag(AppTab.home)

            TabNavigationHost(
                tab: .personalization,
                path: $router.personalizationPath,
                container: container,
                router: router
            )
            .tabItem {
                Label(AppTab.personalization.titleKey, systemImage: AppTab.personalization.systemImage)
            }
            .tag(AppTab.personalization)

            TabNavigationHost(
                tab: .toolbox,
                path: $router.toolboxPath,
                container: container,
                router: router
            )
            .tabItem {
                Label(AppTab.toolbox.titleKey, systemImage: AppTab.toolbox.systemImage)
            }
            .tag(AppTab.toolbox)

            TabNavigationHost(
                tab: .settings,
                path: $router.settingsPath,
                container: container,
                router: router
            )
            .tabItem {
                Label(AppTab.settings.titleKey, systemImage: AppTab.settings.systemImage)
            }
            .tag(AppTab.settings)
            // Phone-visible task signal (sidebar badge is iPad-only).
            .badge(container.blockedCount > 0
                   ? container.blockedCount : container.activeTaskCount)
        }
    }

    private var regularSplitLayout: some View {
        NavigationSplitView {
            List {
                Section {
                    ForEach(AppTab.allCases) { tab in
                        Button {
                            if tab == router.selectedTab {
                                router.popToRoot(tab: tab)
                            } else {
                                router.selectedTab = tab
                            }
                        } label: {
                            HStack {
                                Label(tab.titleKey, systemImage: tab.systemImage)
                                Spacer()
                                if tab == .settings && container.blockedCount > 0 {
                                    StatusBadge(LocalizedStringKey("\(container.blockedCount)"), tone: .critical)
                                } else if tab == .settings && container.activeTaskCount > 0 {
                                    StatusBadge(LocalizedStringKey("\(container.activeTaskCount)"), tone: .accent)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            tab == router.selectedTab
                                ? Color.accentColor.opacity(0.15) : Color.clear)
                        .accessibilityAddTraits(
                            tab == router.selectedTab ? .isSelected : [])
                    }
                }

                Section("sidebar.status") {
                    LabeledContent("home.device", value: container.deviceModelName)
                    LabeledContent("home.system", value: container.systemVersionDescription)
                    if let usage = container.storageUsage, usage.totalBytes > 0 {
                        LabeledContent("home.available_space", value: ByteFormatter.format(usage.availableBytes))
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Osmium")
        } detail: {
            switch router.selectedTab {
            case .home:
                TabNavigationHost(tab: .home, path: $router.homePath, container: container, router: router)
            case .personalization:
                TabNavigationHost(tab: .personalization, path: $router.personalizationPath, container: container, router: router)
            case .toolbox:
                TabNavigationHost(tab: .toolbox, path: $router.toolboxPath, container: container, router: router)
            case .settings:
                TabNavigationHost(tab: .settings, path: $router.settingsPath, container: container, router: router)
            }
        }
    }

    private var tabSelectionBinding: Binding<AppTab> {
        Binding(
            get: { router.selectedTab },
            set: { newTab in
                if newTab == router.selectedTab {
                    router.popToRoot(tab: newTab)
                } else {
                    router.selectedTab = newTab
                }
            }
        )
    }

}

private struct TabNavigationHost: View {
    let tab: AppTab
    @Binding var path: [AppRoute]
    let container: AppContainer
    let router: AppRouter

    /// System-driven pops (native tab-retap pop-to-root, accessibility
    /// escape) write the path directly, bypassing the router's dirty
    /// veto. Refuse a shrink that would remove an editor route while
    /// this tab holds a dirty/applying editor (stage 15); router
    /// methods mutate the path themselves and are unaffected.
    private var guardedPath: Binding<[AppRoute]> {
        Binding(
            get: { path },
            set: { newPath in
                if newPath.count < path.count,
                   router.removalBlocked(
                       tab: tab, removedRoutes: path[newPath.count...]) {
                    router.navigationRefusal = NSLocalizedString(
                        "editor.dirty_navigation_blocked", comment: "")
                    return
                }
                path = newPath
            }
        )
    }

    var body: some View {
        NavigationStack(path: guardedPath) {
            rootContent
                .navigationDestination(for: AppRoute.self) { route in
                    destinationView(for: route)
                }
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        switch tab {
        case .home:
            HomeView(container: container, router: router)
        case .personalization:
            PersonalizationTabView(router: router)
        case .toolbox:
            ToolboxTabView(container: container, router: router)
        case .settings:
            SettingsTabView(container: container, router: router)
        }
    }

    @ViewBuilder
    private func destinationView(for route: AppRoute) -> some View {
        switch route {
        case .fileDirectory(let relativePath):
            FileBrowserView(directoryRelativePath: relativePath, container: container, router: router)
        case .privilegedDirectory(let access, let path):
            PrivilegedDirectoryView(access: access, path: path, router: router)
        case .installedApps:
            InstalledAppsView(router: router)
        case .fileEditor(let relativePath):
            FileTextEditorView(relativePath: relativePath, container: container, router: router, owningTab: tab)
        case .fileViewer(let location, let mode):
            FileViewerView(
                location: location,
                requestedMode: mode,
                container: container,
                router: router,
                owningTab: tab
            )
        case .fileInspector(let relativePath):
            FileInspectorView(relativePath: relativePath, container: container, router: router)
        case .writeValidationWorkspace:
            WriteValidationWorkspaceView(container: container, router: router)
        case .writeValidationFile(let relativePath):
            WriteValidationEditorView(relativePath: relativePath, container: container, router: router)
        case .taskCenter:
            TaskCenterView(container: container, router: router)
        case .systemLog:
            SystemLogView(documentsRootURL: container.documentsRootURL)
        case .taskDetail(let taskID):
            TaskDetailView(taskID: taskID, container: container)
        case .versionLibrary(let assetID):
            VersionLibraryView(assetID: assetID, container: container, router: router)
        case .versionDetail(let versionID):
            VersionDetailView(versionID: versionID, container: container)
        case .module(let destination):
            moduleDestinationView(for: destination)
        }
    }

    @ViewBuilder
    private func moduleDestinationView(for destination: ModuleDestination) -> some View {
        switch destination {
        case .wallet:
            WalletModuleView(store: container.walletStore, blobs: container.blobStore)
        case .statusAppearance:
            StatusAppearanceModuleView(services: container.systemTweaks)
        case .homeIcons:
            HomeIconsModuleView(services: container.appearanceServices)
        case .wallpapersCarPlay:
            WallpapersCarPlayModuleView(services: container.appearanceServices)
        case .audioCapture:
            AudioCaptureModuleView(
                model: AudioCaptureViewModel(
                    registry: container.mediaServices.registry,
                    soundRepository: container.mediaServices.soundRepository,
                    captureStore: container.mediaServices.captureStore
                )
            )
        case .launchKeypads:
            LaunchKeypadsModuleView(
                model: LaunchKeypadsViewModel(
                    registry: container.mediaServices.registry,
                    launchArtworkEngine: container.mediaServices.launchArtworkEngine,
                    passcodeEngine: container.mediaServices.passcodeKeypadEngine,
                    dialerEngine: container.mediaServices.dialerKeypadEngine
                )
            )
        case .appDirectory:
            AppDirectoryModuleView(container: container)
        case .dataBackup:
            DataBackupModuleView(container: container)
        case .cleaner:
            CleanerModuleView(container: container)
        case .storageAnalysis:
            StorageAnalysisView(container: container, router: router)
        case .mobileGestalt:
            MobileGestaltModuleView(services: container.systemTweaks)
        case .systemTweaks:
            SystemTweaksModuleView(services: container.systemTweaks)
        case .camera:
            CameraModuleView(services: container.systemTweaks)
        case .systemAccess:
            SystemAccessModuleView(container: container)
        case .pairingDiagnostics:
            PairingDiagnosticsModuleView(container: container)
        case .shortcutsShare:
            ShortcutsShareModuleView(container: container)
        case .themeLibrary:
            ThemeLibraryView(repository: container.themeRepository)
        case .configTransfer:
            ConfigTransferView(
                engine: container.configMigrationEngine,
                journalReader: container.configMigrationEngine as? any ConfigMigrationJournalReading
            )
        }
    }
}
