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
    public private(set) var isBootstrapped: Bool = false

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
        self.systemTweaks = systemAccess.map { SystemTweakServices(access: $0, context: context) }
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
        self.appToolboxService = AppToolboxService(
            paths: paths,
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: taskCoordinator,
            rootAccessProvider: appRootAccessProvider
        )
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
        self.intentDispatcher = intentDispatcher ?? IntentDispatcher(policyStore: resolvedIntentPolicyStore)
        self.pairingSession = pairingSession ?? DevicePairingSession(
            store: DevicePairingStore(
                directory: paths.stateDirectory.appendingPathComponent("Connectivity/Pairing", isDirectory: true),
                device: systemAccess?.deviceID
                    ?? UIDevice.current.identifierForVendor?.uuidString
                    ?? "local-device"
            ),
            hostModel: UIDevice.current.model
        )
        if let importInboxes {
            self.importInboxes = importInboxes
        } else if let sharedContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.atp01.osmium"
        ) {
            self.importInboxes = ImportAttachmentKind.allCases.map {
                try! ImportInbox(container: sharedContainer, namespace: "default", kind: $0)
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
            container.lastErrorMessage = error.localizedDescription
            return container
        }
    }

    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true

        #if canImport(AppIntents)
        ConnectivityIntentRuntime.shared.installDispatcher(intentDispatcher)
        #endif

        _ = await taskCoordinator.addObserver { [weak self] in
            guard let self else { return }
            await self.refreshAll()
        }

        await runRecoveryScan()
    }

    public func runRecoveryScan() async {
        do {
            let report = try await recoveryUseCase.scanAndRecover()
            lastRecoveryReport = report
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        await refreshAll()
    }

    public func refreshStorageUsage() async {
        if let usage = try? await documentFileService.storageUsage() {
            storageUsage = usage
        }
    }

    public func refreshAll() async {
        do {
            async let loadedTasks = taskStore.allTasks()
            async let loadedVersions = versionStore.allVersions()
            async let loadedFiles = writeValidationUseCase.listFiles()
            async let loadedBlocked = journalStore.blockedJournals()
            async let loadedStorage = documentFileService.storageUsage()

            self.tasks = try await loadedTasks
            self.versions = try await loadedVersions
            self.validationFiles = try await loadedFiles
            self.blockedJournals = try await loadedBlocked
            self.storageUsage = try? await loadedStorage
        } catch {
            lastErrorMessage = error.localizedDescription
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
