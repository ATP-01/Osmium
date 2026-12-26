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
                tab: .files,
                path: $router.filesPath,
                container: container,
                router: router
            )
            .tabItem {
                Label(AppTab.files.titleKey, systemImage: AppTab.files.systemImage)
            }
            .tag(AppTab.files)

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
        }
    }

    private var regularSplitLayout: some View {
        NavigationSplitView {
            List(selection: sidebarSelectionBinding) {
                Section {
                    ForEach(AppTab.allCases) { tab in
                        HStack {
                            Label(tab.titleKey, systemImage: tab.systemImage)
                            Spacer()
                            if tab == .home && container.blockedCount > 0 {
                                StatusBadge(LocalizedStringKey("\(container.blockedCount)"), tone: .critical)
                            } else if tab == .home && container.activeTaskCount > 0 {
                                StatusBadge(LocalizedStringKey("\(container.activeTaskCount)"), tone: .accent)
                            }
                        }
                        .frame(minHeight: 44)
                        .tag(tab)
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
            case .files:
                TabNavigationHost(tab: .files, path: $router.filesPath, container: container, router: router)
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

    private var sidebarSelectionBinding: Binding<AppTab?> {
        Binding(
            get: { router.selectedTab },
            set: { newValue in
                guard let newTab = newValue else { return }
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

    var body: some View {
        NavigationStack(path: $path) {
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
        case .files:
            FilesTabView(container: container, router: router)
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
        case .fileEditor(let relativePath):
            FileTextEditorView(relativePath: relativePath, container: container, router: router)
        case .fileViewer(let location, let mode):
            FileViewerView(
                location: location,
                requestedMode: mode,
                container: container,
                router: router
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
