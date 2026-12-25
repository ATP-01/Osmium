import Foundation
import XCTest
@testable import Osmium

actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

actor FaultInjectingFileSystem: WorkspaceFileSystemProtocol {
    nonisolated let workspaceRootURL: URL
    private let base: LocalWorkspaceFileSystem

    private var tamperNextRereadAfterReplace = false
    private var didReplace = false
    private var stageGateContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseAtStage = false
    private var onStageEntered: (@Sendable () -> Void)?
    private var verifyGateContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseAtVerifyRead = false
    private var onVerifyReadEntered: (@Sendable () -> Void)?
    private var replaceCount = 0

    init(paths: StoragePaths) {
        self.base = LocalWorkspaceFileSystem(paths: paths)
        self.workspaceRootURL = paths.writeValidationDirectory
    }

    func enableTamperNextRereadAfterReplace() {
        tamperNextRereadAfterReplace = true
        didReplace = false
    }

    func pauseAtStage(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseAtStage = true
        onStageEntered = onEntered
    }

    func resumeStageGate() {
        stageGateContinuation?.resume()
        stageGateContinuation = nil
    }

    func pauseAtVerifyRead(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseAtVerifyRead = true
        didReplace = false
        onVerifyReadEntered = onEntered
    }

    func resumeVerifyReadGate() {
        verifyGateContinuation?.resume()
        verifyGateContinuation = nil
    }

    func currentReplaceCount() -> Int {
        replaceCount
    }

    nonisolated func validateRelativePath(_ relativePath: String) throws -> URL {
        try base.validateRelativePath(relativePath)
    }

    func listValidationFiles() async throws -> [WorkspaceFileEntry] {
        try await base.listValidationFiles()
    }

    func snapshot(relativePath: String) async throws -> FileSnapshot {
        try await base.snapshot(relativePath: relativePath)
    }

    func readFileData(relativePath: String) async throws -> Data? {
        if shouldPauseAtVerifyRead && didReplace {
            shouldPauseAtVerifyRead = false
            let callback = onVerifyReadEntered
            onVerifyReadEntered = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                verifyGateContinuation = continuation
                callback?()
            }
        }

        if tamperNextRereadAfterReplace && didReplace {
            tamperNextRereadAfterReplace = false
            return Data("CORRUPTED_BY_FAULT_INJECTION".utf8)
        }
        return try await base.readFileData(relativePath: relativePath)
    }

    func writeStagedFile(data: Data, transactionID: UUID) async throws -> String {
        if shouldPauseAtStage {
            shouldPauseAtStage = false
            let callback = onStageEntered
            onStageEntered = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stageGateContinuation = continuation
                callback?()
            }
        }
        return try await base.writeStagedFile(data: data, transactionID: transactionID)
    }

    func verifyStagedFile(stagedRelativePath: String) async throws -> (sha256: String, bytes: Int64) {
        try await base.verifyStagedFile(stagedRelativePath: stagedRelativePath)
    }

    func atomicReplace(stagedRelativePath: String, targetRelativePath: String) async throws {
        try await base.atomicReplace(stagedRelativePath: stagedRelativePath, targetRelativePath: targetRelativePath)
        didReplace = true
        replaceCount += 1
    }

    func removeTargetFile(relativePath: String) async throws {
        try await base.removeTargetFile(relativePath: relativePath)
    }

    func removeStagedFile(stagedRelativePath: String) async {
        await base.removeStagedFile(stagedRelativePath: stagedRelativePath)
    }
}

struct TestHarness: Sendable {
    let tempRoot: URL
    let paths: StoragePaths
    let fileSystem: FaultInjectingFileSystem
    let blobStore: JSONBlobStore
    let versionStore: JSONVersionStore
    let taskStore: JSONTaskStore
    let journalStore: JSONJournalStore
    let coordinator: TaskCoordinator
    let writeUseCase: WriteValidationUseCase
    let recoveryUseCase: TransactionRecoveryUseCase

    init(name: String = UUID().uuidString) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        let paths = StoragePaths(rootDirectory: root)
        try paths.ensureDirectoriesExist()

        let fs = FaultInjectingFileSystem(paths: paths)
        let blobs = JSONBlobStore(paths: paths)
        let versions = JSONVersionStore(paths: paths)
        let tasks = JSONTaskStore(paths: paths)
        let journals = JSONJournalStore(paths: paths)
        let coordinator = TaskCoordinator(taskStore: tasks)
        let writeUseCase = WriteValidationUseCase(
            fileSystem: fs,
            blobStore: blobs,
            versionStore: versions,
            taskStore: tasks,
            journalStore: journals,
            coordinator: coordinator
        )
        let recoveryUseCase = TransactionRecoveryUseCase(
            fileSystem: fs,
            blobStore: blobs,
            versionStore: versions,
            taskStore: tasks,
            journalStore: journals,
            coordinator: coordinator
        )

        self.tempRoot = root
        self.paths = paths
        self.fileSystem = fs
        self.blobStore = blobs
        self.versionStore = versions
        self.taskStore = tasks
        self.journalStore = journals
        self.coordinator = coordinator
        self.writeUseCase = writeUseCase
        self.recoveryUseCase = recoveryUseCase
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempRoot)
    }
}
