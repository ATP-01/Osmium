import Foundation

public struct TaskStepUpdate: Sendable {
    public let sequence: Int
    public let status: StepStatus
    public let beforeHash: String?
    public let afterHash: String?
    public let detail: String?

    public init(
        sequence: Int,
        status: StepStatus,
        beforeHash: String? = nil,
        afterHash: String? = nil,
        detail: String? = nil
    ) {
        self.sequence = sequence
        self.status = status
        self.beforeHash = beforeHash
        self.afterHash = afterHash
        self.detail = detail
    }
}

public actor TaskCoordinator {
    private let taskStore: any TaskStoreProtocol
    private var lockedAssets: Set<String> = []
    private var assetWaiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Error>)]] = [:]
    private var inFlightByKey: [String: Task<any Sendable, Error>] = [:]
    private var waiterIDsByKey: [String: Set<UUID>] = [:]
    private var runningHandles: [UUID: Task<any Sendable, Error>] = [:]
    /// Tasks cancelled before/without a live handle, so a handle registered
    /// after the cancel request is cancelled instead of running anyway.
    private var cancelledTaskIDs: Set<UUID> = []
    private var observers: [UUID: @Sendable () async -> Void] = [:]

    public init(taskStore: any TaskStoreProtocol) {
        self.taskStore = taskStore
    }

    public func addObserver(_ handler: @escaping @Sendable () async -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    public func allTasks() async throws -> [TaskRecord] {
        try await taskStore.allTasks()
    }

    public func task(id: UUID) async throws -> TaskRecord? {
        try await taskStore.task(id: id)
    }

    public func cancel(taskID: UUID) async {
        cancelledTaskIDs.insert(taskID)
        if let handle = runningHandles[taskID] {
            handle.cancel()
            return
        }
        // No live handle: the record is stale (e.g. queued/running from a
        // previous launch). Persist the terminal cancelled state instead of
        // leaving it cancellable forever. Already-terminal records and
        // blocked-for-manual-resolution records are left untouched.
        guard let record = try? await taskStore.task(id: taskID),
              record.state == .queued || record.state == .running
        else { return }
        await markTaskTerminal(
            taskID: taskID,
            state: .cancelled,
            resultVersionID: nil,
            errorSummary: OsmiumError.cancelled.localizedDescription
        )
    }

    public func withAssetLock<R: Sendable>(
        for assetID: String,
        operation: @Sendable () async throws -> R
    ) async throws -> R {
        try await acquireAssetLock(for: assetID)
        defer { releaseAssetLock(for: assetID) }
        return try await operation()
    }

    public func runTask<R: Sendable>(
        idempotencyKey: String,
        kind: TaskKind,
        assetID: String,
        title: String,
        planHash: String,
        stepNames: [String],
        existingResultResolver: @escaping @Sendable (TaskRecord) async throws -> R?,
        operation: @escaping @Sendable (
            _ taskID: UUID,
            _ reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void,
            _ bindTransaction: @escaping @Sendable (UUID) async -> Void
        ) async throws -> (value: R, resultVersionID: UUID?)
    ) async throws -> R {
        // 1. Coalesce concurrent submissions with the same idempotency key.
        if let existingHandle = inFlightByKey[idempotencyKey] {
            return try await awaitSharedHandle(existingHandle, idempotencyKey: idempotencyKey)
        }

        // 2. Return already completed result for the same idempotency key without re-executing.
        if let completedRecord = try await taskStore.task(idempotencyKey: idempotencyKey),
           completedRecord.state == .completed,
           let resolved = try await existingResultResolver(completedRecord) {
            return resolved
        }

        // Re-check inFlight after suspension point to prevent races.
        if let existingHandle = inFlightByKey[idempotencyKey] {
            return try await awaitSharedHandle(existingHandle, idempotencyKey: idempotencyKey)
        }

        let taskID = UUID()
        let now = Date()
        let steps = stepNames.enumerated().map { index, name in
            TaskStep(taskID: taskID, seq: index, name: name, status: .pending)
        }
        let initialRecord = TaskRecord(
            id: taskID,
            idempotencyKey: idempotencyKey,
            kind: kind,
            assetID: assetID,
            title: title,
            state: .queued,
            planHash: planHash,
            steps: steps,
            createdAt: now,
            updatedAt: now,
            isCancellable: true
        )
        try await taskStore.save(initialRecord)
        notifyObservers()

        let handle = Task<any Sendable, Error> {
            defer {
                Task { await self.finishTracking(idempotencyKey: idempotencyKey, taskID: taskID) }
            }

            do {
                try await self.acquireAssetLock(for: assetID)
            } catch is CancellationError {
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: .cancelled,
                    resultVersionID: nil,
                    errorSummary: OsmiumError.cancelled.localizedDescription
                )
                throw OsmiumError.cancelled
            }

            defer {
                Task { await self.releaseAssetLock(for: assetID) }
            }

            await self.markTaskRunning(taskID: taskID)

            let reportStep: @Sendable (TaskStepUpdate) async -> Void = { update in
                await self.applyStepUpdate(taskID: taskID, update: update)
            }
            let bindTransaction: @Sendable (UUID) async -> Void = { transactionID in
                await self.attachTransaction(taskID: taskID, transactionID: transactionID)
            }

            do {
                let outcome = try await operation(taskID, reportStep, bindTransaction)
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: .completed,
                    resultVersionID: outcome.resultVersionID,
                    errorSummary: nil
                )
                return outcome.value
            } catch is CancellationError {
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: .cancelled,
                    resultVersionID: nil,
                    errorSummary: OsmiumError.cancelled.localizedDescription
                )
                throw OsmiumError.cancelled
            } catch OsmiumError.cancelled {
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: .cancelled,
                    resultVersionID: nil,
                    errorSummary: OsmiumError.cancelled.localizedDescription
                )
                throw OsmiumError.cancelled
            } catch let error as OsmiumError {
                let terminalState: TaskState
                if case .assetBlockedForRecovery = error {
                    terminalState = .blockedForManualResolution
                } else {
                    terminalState = .failed
                }
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: terminalState,
                    resultVersionID: nil,
                    errorSummary: error.localizedDescription
                )
                throw error
            } catch {
                await self.markTaskTerminal(
                    taskID: taskID,
                    state: .failed,
                    resultVersionID: nil,
                    errorSummary: error.localizedDescription
                )
                throw error
            }
        }

        inFlightByKey[idempotencyKey] = handle
        runningHandles[taskID] = handle
        if cancelledTaskIDs.contains(taskID) {
            handle.cancel()
        }

        return try await awaitSharedHandle(handle, idempotencyKey: idempotencyKey)
    }

    private func awaitSharedHandle<R: Sendable>(
        _ handle: Task<any Sendable, Error>,
        idempotencyKey: String
    ) async throws -> R {
        let waiterID = UUID()
        waiterIDsByKey[idempotencyKey, default: []].insert(waiterID)
        defer {
            removeWaiter(waiterID, for: idempotencyKey)
        }

        return try await withTaskCancellationHandler {
            let raw = try await handle.value
            guard let typed = raw as? R else {
                throw OsmiumError.ioFailed("Unexpected task result type.")
            }
            return typed
        } onCancel: {
            Task {
                await self.handleWaiterCancellation(waiterID: waiterID, idempotencyKey: idempotencyKey)
            }
        }
    }

    private func removeWaiter(_ waiterID: UUID, for idempotencyKey: String) {
        guard var set = waiterIDsByKey[idempotencyKey] else { return }
        set.remove(waiterID)
        if set.isEmpty {
            waiterIDsByKey.removeValue(forKey: idempotencyKey)
        } else {
            waiterIDsByKey[idempotencyKey] = set
        }
    }

    private func handleWaiterCancellation(waiterID: UUID, idempotencyKey: String) {
        removeWaiter(waiterID, for: idempotencyKey)
        if waiterIDsByKey[idempotencyKey]?.isEmpty ?? true {
            inFlightByKey[idempotencyKey]?.cancel()
        }
    }

    private func finishTracking(idempotencyKey: String, taskID: UUID) {
        inFlightByKey.removeValue(forKey: idempotencyKey)
        runningHandles.removeValue(forKey: taskID)
        cancelledTaskIDs.remove(taskID)
        notifyObservers()
    }

    private func acquireAssetLock(for assetID: String) async throws {
        try Task.checkCancellation()
        if !lockedAssets.contains(assetID) {
            lockedAssets.insert(assetID)
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if !self.lockedAssets.contains(assetID) {
                    self.lockedAssets.insert(assetID)
                    continuation.resume()
                } else {
                    self.assetWaiters[assetID, default: []].append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(assetID: assetID, waiterID: waiterID)
            }
        }
    }

    private func cancelWaiter(assetID: String, waiterID: UUID) {
        guard var queue = assetWaiters[assetID],
              let idx = queue.firstIndex(where: { $0.id == waiterID })
        else {
            return
        }
        let waiter = queue.remove(at: idx)
        if queue.isEmpty {
            assetWaiters.removeValue(forKey: assetID)
        } else {
            assetWaiters[assetID] = queue
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseAssetLock(for assetID: String) {
        if var queue = assetWaiters[assetID], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                assetWaiters.removeValue(forKey: assetID)
            } else {
                assetWaiters[assetID] = queue
            }
            next.continuation.resume()
        } else {
            lockedAssets.remove(assetID)
        }
    }

    private func markTaskRunning(taskID: UUID) async {
        guard var record = try? await taskStore.task(id: taskID) else { return }
        record.state = .running
        record.updatedAt = Date()
        try? await taskStore.save(record)
        notifyObservers()
    }

    private func attachTransaction(taskID: UUID, transactionID: UUID) async {
        guard var record = try? await taskStore.task(id: taskID) else { return }
        record.transactionID = transactionID
        record.updatedAt = Date()
        try? await taskStore.save(record)
        notifyObservers()
    }

    private func applyStepUpdate(taskID: UUID, update: TaskStepUpdate) async {
        guard var record = try? await taskStore.task(id: taskID),
              record.steps.indices.contains(update.sequence)
        else { return }
        let now = Date()
        var step = record.steps[update.sequence]
        step.status = update.status
        if update.status == .running && step.startedAt == nil {
            step.startedAt = now
        }
        if update.status == .completed || update.status == .failed || update.status == .skipped {
            step.finishedAt = now
        }
        if let beforeHash = update.beforeHash {
            step.beforeHash = beforeHash
        }
        if let afterHash = update.afterHash {
            step.afterHash = afterHash
        }
        if let detail = update.detail {
            step.detail = detail
        }
        record.steps[update.sequence] = step
        record.checkpoint = step.name
        record.updatedAt = now
        try? await taskStore.save(record)
        notifyObservers()
    }

    private func markTaskTerminal(
        taskID: UUID,
        state: TaskState,
        resultVersionID: UUID?,
        errorSummary: String?
    ) async {
        guard var record = try? await taskStore.task(id: taskID) else { return }
        let now = Date()
        record.state = state
        record.updatedAt = now
        record.completedAt = now
        record.resultVersionID = resultVersionID
        record.errorSummary = errorSummary
        record.isCancellable = false
        try? await taskStore.save(record)
        notifyObservers()
    }

    private func notifyObservers() {
        let currentObservers = Array(observers.values)
        for observer in currentObservers {
            Task { await observer() }
        }
    }
}
