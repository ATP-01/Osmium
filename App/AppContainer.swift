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
        mediaCaptureProvider: (any NotificationCaptureProviding)? = nil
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
        self.appToolboxService = AppToolboxService(
            paths: paths,
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: taskCoordinator,
            rootAccessProvider: appRootAccessProvider
        )
        self.mediaServices = MediaEngineServices(
            paths: paths,
            journalStore: journalStore,
            blobStore: blobStore,
            rootProvider: mediaRootProvider,
            captureProvider: mediaCaptureProvider
        )
    }

    public static func makeDefault(
        walletRootAccess: (any WalletPassesRootAccess)? = nil,
        systemAccess: (any SystemTweakAccessProvider)? = nil,
        appearanceAuthorization: (any AppearanceAuthorizationProvider)? = nil,
        appRootAccessProvider: (any AppRootAccessProvider)? = nil,
        mediaRootProvider: (any MediaRootProviding)? = nil,
        mediaCaptureProvider: (any NotificationCaptureProviding)? = nil
    ) -> AppContainer {
        makeDefault(
            walletRootAccess: walletRootAccess,
            systemAccess: systemAccess,
            appearanceAuthorization: appearanceAuthorization,
            appRootAccessProvider: appRootAccessProvider,
            mediaRootProvider: mediaRootProvider,
            mediaCaptureProvider: mediaCaptureProvider,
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
                mediaCaptureProvider: mediaCaptureProvider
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
                mediaCaptureProvider: mediaCaptureProvider
            )
            container.lastErrorMessage = error.localizedDescription
            return container
        }
    }

    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true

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
