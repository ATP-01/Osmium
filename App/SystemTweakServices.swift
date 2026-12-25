import Foundation

public protocol SystemTweakAccessProvider: Sendable {
    var lease: AuthorizedAccessLease { get }
    var preferencesDirectory: URL { get }
    var springBoardDirectory: URL { get }
    var badgeDatabase: URL { get }
    var gestaltFile: URL { get }
    var deviceID: String { get }
}

struct SystemTweakServices: Sendable {
    let executor: AuthorizedFileTransactionExecutor
    let preferences: PreferenceDomainRepository
    let camera: any CameraPatchEngineProtocol
    let glass: GlassPolicyEngine
    let badges: any BadgeRepositoryProtocol
    let status: StatusOverrideEngine
    let gestalt: GestaltRepository
    let deviceID: String

    init(access: any SystemTweakAccessProvider, context: SystemTweaksTransactionContext) {
        let storage = context.paths.rootDirectory.appendingPathComponent("SystemTweaks", isDirectory: true)
        let executor = AuthorizedFileTransactionExecutor(context: context, lease: access.lease)
        self.executor = executor
        let preferences = PreferenceDomainRepository(
            preferencesDirectoryURL: access.preferencesDirectory, storageDirectory: storage,
            executor: executor, activationService: ActivationService(),
            // Upstream tools write preference plists in place under the
            // Library lease; a staged temp file + rename is not always
            // covered by the granted sandbox extension.
            writeStrategy: .inPlace
        )
        self.preferences = preferences
        camera = CameraPatchEngine(repository: preferences)
        glass = GlassPolicyEngine(repository: preferences)
        badges = BadgeRepository(databaseURL: access.badgeDatabase, storageDirectory: storage, executor: executor, writeStrategy: .inPlace)
        status = StatusOverrideEngine(
            springBoardDirectoryURL: access.springBoardDirectory, storageDirectory: storage,
            executor: executor, format: .defaultFor(), writeStrategy: .inPlace
        )
        deviceID = access.deviceID
        gestalt = GestaltRepository(
            deviceURL: access.gestaltFile, storageDirectory: storage.appendingPathComponent("Gestalt"),
            deviceID: deviceID, executor: executor
        )
    }

    func verify(_ results: [PreferenceDomainWriteResult]) async throws {
        guard !results.isEmpty else { throw TweakFailure.noChange }
        for result in results {
            let url = await preferences.domainURL(for: result.domain)
            let snapshot = try executor.readSnapshot(at: url).snapshot
            guard let receipt = result.receipt, receipt.verifiedExisted == snapshot.existed,
                  receipt.verifiedHash == snapshot.sha256 else {
                throw SystemTweaksError.writeVerificationFailed(result.domain.rawValue)
            }
        }
    }
}

enum TweakFailure: LocalizedError {
    case noChange, mismatch, stale, unauthorized

    var errorDescription: String? {
        switch self {
        case .noChange: tweakString("tweaks.no_changes_to_write")
        case .mismatch: tweakString("tweaks.error.readback")
        case .stale: tweakString("tweaks.error.stale")
        case .unauthorized: tweakString("tweaks.system_access_required")
        }
    }
}

private func localizedAppName(_ name: String) -> String {
    switch name {
    case "Camera": tweakString("tweaks.camera")
    case "Settings": tweakString("tweaks.settings")
    default: name
    }
}

extension ActivationRequirement {
    var pendingText: String {
        switch self {
        case .immediate: ""
        case .relaunchApp(let name):
            tweakString("tweaks.activation.relaunch", localizedAppName(name))
        case .respring: tweakString("tweaks.activation.respring")
        case .rebootDaemon: tweakString("tweaks.activation.services")
        case .rebootRequired(let forbidden):
            forbidden ? tweakString("tweaks.activation.restart_only") : tweakString("tweaks.activation.restart")
        }
    }
}

func verifiedMessage(_ requirements: [ActivationRequirement]) -> String {
    let pending = requirements.contains(.rebootRequired(forbidsRespring: true))
        ? [ActivationRequirement.rebootRequired(forbidsRespring: true).pendingText]
        : Set(requirements.map(\.pendingText)).sorted()
    return ([tweakString("tweaks.changes_written_and_verified")] + pending.filter { !$0.isEmpty }).joined(separator: "\n")
}
