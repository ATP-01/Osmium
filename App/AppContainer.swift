import Foundation
import Observation
import UIKit

@MainActor
@Observable
public final class AppContainer {
    let systemTweaks: SystemTweakServices?
    public let paths: StoragePaths
    public let documentsRootURL: URL
    public let fileSystem: LocalWorkspaceFileSystem
    public let blobStore: JSONBlobStore
    public let versionStore: JSONVersionStore
    public let taskStore: JSONTaskStore
    public let journalStore: JSONJournalStore
    public let taskCoordinator: TaskCoordinator
    public let writeValidationUseCase: WriteValidationUseCase
    public let recoveryUseCase: TransactionRecoveryUseCase
    public let documentFileService: DocumentFileService
    public let walletStore: any WalletStoreProtocol
    public let moduleDraftStore: ModuleDraftStore
    public let appearanceServices: AppearanceServices?
    public let appToolboxService: AppToolboxService
    public let mediaServices: MediaEngineServices
    public let themeRepository: any ThemeRepositoryProtocol
    public let configMigrationEngine: any ConfigMigrationProtocol
    public let settingsPreferenceStore: any SettingsPreferenceStoreProtocol
    let connectivitySessionLog: ConnectivitySessionLog
    let connectivityConsoleController: ConnectivityConsoleController
    let connectivityDiagnosticsEngine: ConnectivityDiagnosticsEngine
    public let pairingSession: DevicePairingSession
    public let intentPolicyStore: any IntentPolicyStore
    public let intentDispatcher: IntentDispatcher
    public let importInboxes: [ImportInbox]

    /// viewer/editor engines. Built once so every page shares the same codec,
    /// patcher and journal bridge.
    public let editorServices: EditorEngineServices

    public private(set) var tasks: [TaskRecord] = []
    public private(set) var versions: [VersionRecord] = []
    public private(set) var validationFiles: [WriteValidationFile] = []
    public private(set) var blockedJournals: [WriteTransactionJournal] = []
    public private(set) var lastRecoveryReport: RecoveryScanReport?
    public private(set) var storageUsage: StorageUsageInfo?
    public private(set) var lastErrorMessage: String?
    /// Storage-fallback warning: separate channel so a successful
    /// recovery scan cannot erase it before the user sees it.
    public private(set) var storageFallbackWarning: String?
    private enum ErrorSource { case recovery, refresh }
    private var lastErrorSource: ErrorSource?
    private var refreshGeneration = 0
    private var isBootstrapping = false
    /// Both channels: fallback warning must not mask later errors.
    /// Deduped: identical text twice is noise and would give the
    /// ForEach(id: \.self) consumers duplicate identities.
    public var displayErrorMessages: [String] {
        var seen: Set<String> = []
        return [storageFallbackWarning, lastErrorMessage]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
    }
    public private(set) var isBootstrapped: Bool = false
    /// Active theme package, consumed as the accent tint by the Settings
    /// tab and theme library. `nil` is the default (system accent).
    public private(set) var activeTheme: ThemePackage?
    private var themeChangeObserver: NSObjectProtocol?
    private var taskObserverID: UUID?

    public var selectedRecoveryJournal: WriteTransactionJournal?

    public let appGroupIdentifier = "group.atp01.osmium"

    public var deviceModelName: String {
        UIDevice.current.model
    }

    public var systemVersionDescription: String {
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    public var activeTasks: [TaskRecord] {
        tasks.filter { $0.state == .running || $0.state == .queued }
    }

    public var activeTaskCount: Int {
        activeTasks.count
    }

    public var blockedCount: Int {
        blockedJournals.count
    }

    public init(
        paths: StoragePaths,
        documentsRootURL: URL? = nil,
        walletRootAccess: (any WalletPassesRootAccess)? = nil,
        systemAccess: (any SystemTweakAccessProvider)? = nil,
        appearanceAuthorization: (any AppearanceAuthorizationProvider)? = nil,
        appearanceHooks: AppearanceServiceHooks = AppearanceServiceHooks(),
        appRootAccessProvider: (any AppRootAccessProvider)? = nil,
        mediaRootProvider: (any MediaRootProviding)? = nil,
        mediaCaptureProvider: (any NotificationCaptureProviding)? = nil,
        themeRepository: (any ThemeRepositoryProtocol)? = nil,
        configMigrationEngine: (any ConfigMigrationProtocol)? = nil,
        settingsPreferenceStore: (any SettingsPreferenceStoreProtocol)? = nil,
        pairingSession: DevicePairingSession? = nil,
        intentPolicyStore: (any IntentPolicyStore)? = nil,
        intentDispatcher: IntentDispatcher? = nil,
        importInboxes: [ImportInbox]? = nil
    ) {
        self.paths = paths
        let resolvedDocs = documentsRootURL ?? DocumentFileService.defaultDocumentsDirectory()
        self.documentsRootURL = resolvedDocs
        self.fileSystem = LocalWorkspaceFileSystem(paths: paths)
        self.blobStore = JSONBlobStore(paths: paths)
        self.versionStore = JSONVersionStore(paths: paths)
        self.taskStore = JSONTaskStore(paths: paths)
        self.journalStore = JSONJournalStore(paths: paths)
        self.taskCoordinator = TaskCoordinator(taskStore: taskStore)
        let context = SystemTweaksTransactionContext(
            paths: paths, blobStore: blobStore, versionStore: versionStore,
            taskStore: taskStore, journalStore: journalStore, coordinator: taskCoordinator
        )
        let resolvedSystemTweaks = systemAccess.map { SystemTweakServices(access: $0, context: context) }
        self.systemTweaks = resolvedSystemTweaks
        if let authorizer = appearanceAuthorization?.appearanceAuthorizer() {
            self.appearanceServices = AppearanceServices(
                authorizer: authorizer,
                paths: paths,
                blobStore: blobStore,
                versionStore: versionStore,
                journalStore: journalStore,
                coordinator: taskCoordinator,
                deviceID: systemAccess?.deviceID ?? "local-device",
                hooks: appearanceHooks
            )
        } else {
            self.appearanceServices = nil
        }
        self.walletStore = WalletStore(
            paths: paths,
            rootAccess: DeviceWalletRootAccess(provider: walletRootAccess),
            blobStore: blobStore,
            versionStore: versionStore,
            taskStore: taskStore,
            coordinator: taskCoordinator
        )
        self.writeValidationUseCase = WriteValidationUseCase(
            fileSystem: fileSystem,
            blobStore: blobStore,
            versionStore: versionStore,
            taskStore: taskStore,
            journalStore: journalStore,
            coordinator: taskCoordinator
        )
        self.recoveryUseCase = TransactionRecoveryUseCase(
            fileSystem: fileSystem,
            blobStore: blobStore,
            versionStore: versionStore,
            taskStore: taskStore,
            journalStore: journalStore,
            coordinator: taskCoordinator
        )
        self.documentFileService = DocumentFileService(
            rootURL: resolvedDocs,
            blobStore: blobStore,
            versionStore: versionStore,
            storagePaths: paths
        )
        self.moduleDraftStore = ModuleDraftStore(paths: paths)
        self.editorServices = EditorEngineServices(
            journalBridge: OsmiumEditorJournalBridge(
                blobStore: blobStore,
                versionStore: versionStore,
                journalStore: journalStore
            ),
            inspectorRootURL: resolvedDocs.appendingPathComponent("Inspectors", isDirectory: true)
        )
        let resolvedAppToolboxService = AppToolboxService(
            paths: paths,
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: taskCoordinator,
            rootAccessProvider: appRootAccessProvider
        )
        self.appToolboxService = resolvedAppToolboxService
        let mediaServices = MediaEngineServices(
            paths: paths,
            journalStore: journalStore,
            blobStore: blobStore,
            rootProvider: mediaRootProvider,
            captureProvider: mediaCaptureProvider
        )
        self.themeRepository = themeRepository
            ?? LocalThemeRepository(rootDirectory: paths.stateDirectory.appendingPathComponent("themes", isDirectory: true))
        self.configMigrationEngine = configMigrationEngine
            ?? ConfigMigrationEngine(rootDirectory: paths.stateDirectory.appendingPathComponent("config", isDirectory: true))
        self.settingsPreferenceStore = settingsPreferenceStore ?? UserDefaultsSettingsPreferenceStore()
        self.mediaServices = mediaServices
        let resolvedIntentPolicyStore = intentPolicyStore ?? UserDefaultsIntentPolicyStore()
        self.intentPolicyStore = resolvedIntentPolicyStore
        // Real backends for the app-maintenance and badge intents. There is
        // no SpringBoard-refresh backend in this build, so that backend
        // stays nil and its intents/toggle are hidden/disabled honestly.
        self.intentDispatcher = intentDispatcher ?? IntentDispatcher(
            policyStore: resolvedIntentPolicyStore,
            appBackend: AppToolboxIntentBackend(service: resolvedAppToolboxService),
            badgeBackend: resolvedSystemTweaks.map {
                BadgeRepositoryIntentBackend(repository: $0.badges)
            },
            springBoardBackend: nil
        )
        self.pairingSession = pairingSession ?? DevicePairingSession(
            store: DevicePairingStore(
                directory: paths.stateDirectory.appendingPathComponent("Connectivity/Pairing", isDirectory: true),
                device: systemAccess?.deviceID
                    ?? UIDevice.current.identifierForVendor?.uuidString
                    ?? "local-device"
            ),
            // Background-task keep-alive so switching to Settings to
            // enter the PIN does not suspend the Bonjour advertiser
            // immediately (full audio keep-alive remains future work).
            keepAlive: ConnectivityBackgroundKeepAlive(),
            hostModel: UIDevice.current.model
        )
        if let importInboxes {
            self.importInboxes = importInboxes
        } else if let sharedContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.atp01.osmium"
        ) {
            // A kind that cannot be constructed is dropped; an empty
            // result gates the inbox UI with an explanation instead of
            // crashing on a force-try.
            self.importInboxes = ImportAttachmentKind.allCases.compactMap {
                try? ImportInbox(container: sharedContainer, namespace: "default", kind: $0)
            }
        } else {
            self.importInboxes = []
        }
        let sessionLog = ConnectivitySessionLog(
            directory: paths.stateDirectory.appendingPathComponent("Connectivity/Logs", isDirectory: true)
        )
        self.connectivitySessionLog = sessionLog
        self.connectivityConsoleController = ConnectivityConsoleController(
            captureStore: mediaServices.captureStore,
            sessionLog: sessionLog
        )
        self.connectivityDiagnosticsEngine = ConnectivityDiagnosticsEngine(
            environment: ConnectivityDiagnosticsEnvironment(
                documentsRootURL: resolvedDocs,
                scratchDirectory: paths.stateDirectory.appendingPathComponent("Connectivity/Scratch", isDirectory: true),
                storagePaths: paths,
                versionStore: versionStore,
                journalStore: journalStore,
                blobStore: blobStore,
                sessionLog: sessionLog
            )
        )
    }

    public static func makeDefault(
        walletRootAccess: (any WalletPassesRootAccess)? = nil,
        systemAccess: (any SystemTweakAccessProvider)? = nil,
        appearanceAuthorization: (any AppearanceAuthorizationProvider)? = nil,
        appRootAccessProvider: (any AppRootAccessProvider)? = nil,
        mediaRootProvider: (any MediaRootProviding)? = nil,
        mediaCaptureProvider: (any NotificationCaptureProviding)? = nil,
        pairingSession: DevicePairingSession? = nil,
        intentPolicyStore: (any IntentPolicyStore)? = nil,
        intentDispatcher: IntentDispatcher? = nil,
        importInboxes: [ImportInbox]? = nil
    ) -> AppContainer {
        makeDefault(
            walletRootAccess: walletRootAccess,
            systemAccess: systemAccess,
            appearanceAuthorization: appearanceAuthorization,
            appRootAccessProvider: appRootAccessProvider,
            mediaRootProvider: mediaRootProvider,
            mediaCaptureProvider: mediaCaptureProvider,
            pairingSession: pairingSession,
            intentPolicyStore: intentPolicyStore,
            intentDispatcher: intentDispatcher,
            importInboxes: importInboxes,
            resolvePaths: { try StoragePaths.defaultApplicationSupport() }
        )
    }

    static func makeDefault(
        walletRootAccess: (any WalletPassesRootAccess)? = nil,
        systemAccess: (any SystemTweakAccessProvider)?,
        appearanceAuthorization: (any AppearanceAuthorizationProvider)? = nil,
        appRootAccessProvider: (any AppRootAccessProvider)? = nil,
        mediaRootProvider: (any MediaRootProviding)? = nil,
        mediaCaptureProvider: (any NotificationCaptureProviding)? = nil,
        pairingSession: DevicePairingSession? = nil,
        intentPolicyStore: (any IntentPolicyStore)? = nil,
        intentDispatcher: IntentDispatcher? = nil,
        importInboxes: [ImportInbox]? = nil,
        resolvePaths: () throws -> StoragePaths
    ) -> AppContainer {
        do {
            let paths = try resolvePaths()
            try paths.ensureDirectoriesExist()
            return AppContainer(
                paths: paths,
                walletRootAccess: walletRootAccess,
                systemAccess: systemAccess,
                appearanceAuthorization: appearanceAuthorization,
                appRootAccessProvider: appRootAccessProvider,
                mediaRootProvider: mediaRootProvider,
                mediaCaptureProvider: mediaCaptureProvider,
                pairingSession: pairingSession,
                intentPolicyStore: intentPolicyStore,
                intentDispatcher: intentDispatcher,
                importInboxes: importInboxes
            )
        } catch {
            let fallback = StoragePaths(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("Osmium", isDirectory: true)
            )
            try? fallback.ensureDirectoriesExist()
            let container = AppContainer(
                paths: fallback,
                walletRootAccess: walletRootAccess,
                systemAccess: systemAccess,
                appearanceAuthorization: appearanceAuthorization,
                appRootAccessProvider: appRootAccessProvider,
                mediaRootProvider: mediaRootProvider,
                mediaCaptureProvider: mediaCaptureProvider,
                pairingSession: pairingSession,
                intentPolicyStore: intentPolicyStore,
                intentDispatcher: intentDispatcher,
                importInboxes: importInboxes
            )
            container.storageFallbackWarning = error.localizedDescription
            return container
        }
    }

    public func bootstrap() async {
        guard !isBootstrapped, !isBootstrapping else { return }
        isBootstrapping = true
        defer { isBootstrapping = false }

        #if canImport(AppIntents)
        ConnectivityIntentRuntime.shared.installDispatcher(intentDispatcher)
        #endif

        if themeChangeObserver == nil {
            themeChangeObserver = NotificationCenter.default.addObserver(
                forName: .osmiumActiveThemeDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.refreshActiveTheme()
                }
            }
        }
        await refreshActiveTheme()

        // Install once: a cancelled bootstrap is retryable, and a
        // second observer would double every refresh for life.
        if taskObserverID == nil {
            taskObserverID = await taskCoordinator.addObserver { [weak self] in
                guard let self else { return }
                await self.refreshAll()
            }
        }

        await runRecoveryScan()
        // Only latch on completion: a cancelled bootstrap must be
        // retryable or the observer may never install.
        if !Task.isCancelled { isBootstrapped = true }
    }

    /// Seeds the built-in themes (first launch) and reloads the active
    /// theme so accent consumers see the stored selection.
    public func refreshActiveTheme() async {
        if let local = themeRepository as? LocalThemeRepository {
            try? await local.seedBuiltInThemes()
        }
        do {
            activeTheme = try await themeRepository.activeTheme()
        } catch {
            activeTheme = nil
        }
    }

    /// True only when the scan actually completed; callers must
    /// not report a clean recovery state on a swallowed failure.
    @discardableResult
    public func runRecoveryScan() async -> Bool {
        var completed = false
        do {
            let report = try await recoveryUseCase.scanAndRecover()
            lastRecoveryReport = report
            completed = true
            if lastErrorSource == .recovery {
                lastErrorMessage = nil; lastErrorSource = nil
            }
        } catch is CancellationError {
        } catch {
            lastErrorMessage = error.localizedDescription
            lastErrorSource = .recovery
        }
        await refreshAll()
        return completed
    }

    public func refreshStorageUsage() async {
        if let usage = try? await documentFileService.storageUsage() {
            storageUsage = usage
        }
    }

    public func refreshAll() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        // Shielded: a cancelled newer refresh must not invalidate
        // an older in-flight one and leave state stale with no
        // error. The work runs unstructured; caller cancellation
        // does not reach it (stage 13).
        await Task { @MainActor in
            await self.performRefresh(generation: generation)
        }.value
    }

    private func performRefresh(generation: Int) async {
        do {
            async let loadedTasks = taskStore.allTasks()
            async let loadedVersions = versionStore.allVersions()
            async let loadedFiles = writeValidationUseCase.listFiles()
            async let loadedBlocked = journalStore.blockedJournals()
            async let loadedStorage = documentFileService.storageUsage()

            // Gather first, publish atomically, latest only: a slow
            // older refresh must not regress newer state.
            let newTasks = try await loadedTasks
            let newVersions = try await loadedVersions
            let newFiles = try await loadedFiles
            let newBlocked = try await loadedBlocked
            let newStorage = try? await loadedStorage
            guard generation == refreshGeneration else { return }
            self.tasks = newTasks
            self.versions = newVersions
            self.validationFiles = newFiles
            self.blockedJournals = newBlocked
            if let newStorage { self.storageUsage = newStorage }
            if lastErrorSource == .refresh {
                lastErrorMessage = nil; lastErrorSource = nil
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == refreshGeneration else { return }
            lastErrorMessage = error.localizedDescription
            lastErrorSource = .refresh
        }
    }

    public func cancelTask(id: UUID) async {
        await taskCoordinator.cancel(taskID: id)
        await refreshAll()
    }

    public func resolveBlockedJournal(
        transactionID: UUID,
        choice: ManualRecoveryChoice
    ) async throws {
        _ = try await recoveryUseCase.resolveManually(transactionID: transactionID, choice: choice)
        selectedRecoveryJournal = nil
        await refreshAll()
    }

    public func journal(id: UUID) async -> WriteTransactionJournal? {
        try? await journalStore.journal(id: id)
    }
}
