import Foundation

/// Stage of a cache scan/clean operation (0.3.9 progress).
///
/// Determinate stages carry a real completed/total count from the
/// loop that does the work; stages whose total is not known before
/// they run (authorization, root listing, crash-log tree) carry
/// `nil` counts and the UI shows an indeterminate indicator with
/// stage text instead of a fabricated percentage.
public enum CacheOperationStage: Sendable, Hashable {
    case acquiringAuthorization
    case listingContainers
    case identifyingContainers
    case measuringCaches
    case scanningCustomTargets
    case scanningCrashLogs
    case cleaningEntries
    case verifyingRescan
}

/// Immutable progress snapshot handed from the scan/clean engines
/// to the view model through a `@Sendable` callback.
public struct CacheOperationProgress: Sendable, Equatable {
    public let stage: CacheOperationStage
    /// 1-based step within the operation (e.g. clean = 1 of 2,
    /// rescan = 2 of 2); `nil` when the operation has one phase.
    public let stepIndex: Int?
    public let stepCount: Int?
    /// Items finished in this stage; `nil` = indeterminate stage.
    public let completed: Int?
    /// Items in this stage; `nil` or `<= 0` = total unknown, the
    /// UI must not render a percentage or a full bar.
    public let total: Int?
    /// Item currently being processed (app/container name).
    public let currentLabel: String?
    /// Bytes accumulated so far (reclaimable while measuring,
    /// deleted while cleaning), when the engine tracks them.
    public let bytesSoFar: UInt64?

    public init(
        stage: CacheOperationStage,
        stepIndex: Int? = nil,
        stepCount: Int? = nil,
        completed: Int? = nil,
        total: Int? = nil,
        currentLabel: String? = nil,
        bytesSoFar: UInt64? = nil
    ) {
        self.stage = stage
        self.stepIndex = stepIndex
        self.stepCount = stepCount
        self.completed = completed
        self.total = total
        self.currentLabel = currentLabel
        self.bytesSoFar = bytesSoFar
    }

    /// True only when a real fraction can be shown.
    public var isDeterminate: Bool {
        guard let completed, let total, total > 0 else { return false }
        return completed >= 0 && completed <= total
    }

    /// Same snapshot re-labelled as step `index` of `count`
    /// (clean phase 1, rescan phase 2).
    public func withStep(index: Int, count: Int) -> CacheOperationProgress {
        CacheOperationProgress(
            stage: stage, stepIndex: index, stepCount: count,
            completed: completed, total: total,
            currentLabel: currentLabel, bytesSoFar: bytesSoFar)
    }

    /// Same counts under a different stage (rescan internals are
    /// reported as verification while keeping their real counts).
    public func withStage(_ stage: CacheOperationStage) -> CacheOperationProgress {
        CacheOperationProgress(
            stage: stage, stepIndex: stepIndex, stepCount: stepCount,
            completed: completed, total: total,
            currentLabel: currentLabel, bytesSoFar: bytesSoFar)
    }
}

public typealias CacheProgressCallback =
    @Sendable (CacheOperationProgress) -> Void

/// Coalescing throttle between engine progress callbacks (419
/// containers x several stages) and the main-actor UI.
///
/// Rules:
/// - first event, stage changes and the stage-final value
///   (`completed == total`) publish immediately, so the bar can
///   always reach e.g. 419/419 instead of stopping at 408/419;
/// - routine advances publish at most every `interval`
///   (default 100 ms, ~10 Hz); events inside the window only
///   overwrite the pending snapshot (trailing-edge flush keeps
///   at most one scheduled main-actor delivery);
/// - `invalidate()` (operation end/cancel) bumps the generation
///   and drops the pending snapshot, so a late delivery can
///   never overwrite the finished state;
/// - after `stopAccepting()` (user tapped cancel) further
///   events are dropped, freezing the bar at the last count;
/// - every published event carries a lock-assigned sequence
///   number. Publishing happens after unlocking (a callback
///   must never run under the lock), so a flush that grabbed
///   an older snapshot can reach the consumer after a newer
///   immediate publish; the consumer drops any sequence that
///   is not newer than the last one it applied, so the bar
///   can never go backwards.
public final class CacheProgressThrottler: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let publish:
        @Sendable (CacheOperationProgress, UInt64) -> Void

    private var generation: UInt64 = 0
    private var sequence: UInt64 = 0
    private var accepting = true
    private var lastStage: CacheOperationStage?
    private var lastPublishedAt: ContinuousClock.Instant?
    private var pending: (progress: CacheOperationProgress,
                          sequence: UInt64)?
    private var flushScheduled = false

    public init(
        interval: Duration = .milliseconds(100),
        now: @escaping @Sendable () -> ContinuousClock.Instant = {
            ContinuousClock.now
        },
        publish: @escaping @Sendable (
            CacheOperationProgress, UInt64
        ) -> Void
    ) {
        self.interval = interval
        self.now = now
        self.publish = publish
    }

    public func submit(_ progress: CacheOperationProgress) {
        lock.lock()
        guard accepting else {
            lock.unlock()
            return
        }
        let instant = now()
        let stageChanged = lastStage != progress.stage
        let isFinal = progress.isDeterminate
            && progress.completed == progress.total
        let due = lastPublishedAt.map {
            instant - $0 >= interval
        } ?? true
        sequence &+= 1
        let eventSequence = sequence
        if stageChanged || isFinal || due {
            pending = nil
            lastStage = progress.stage
            lastPublishedAt = instant
            lock.unlock()
            publish(progress, eventSequence)
            return
        }
        pending = (progress, eventSequence)
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        let scheduledGeneration = generation
        lock.unlock()
        if shouldSchedule {
            let delay = interval
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                self?.flush(generation: scheduledGeneration)
            }
        }
    }

    private func flush(generation scheduledGeneration: UInt64) {
        lock.lock()
        flushScheduled = false
        guard accepting, scheduledGeneration == generation,
              let pendingEvent = pending
        else {
            pending = nil
            lock.unlock()
            return
        }
        pending = nil
        lastStage = pendingEvent.progress.stage
        lastPublishedAt = now()
        lock.unlock()
        publish(pendingEvent.progress, pendingEvent.sequence)
    }

    /// User cancelled: freeze at the last published count and
    /// drop everything still in flight.
    public func stopAccepting() {
        lock.lock()
        accepting = false
        pending = nil
        lock.unlock()
    }

    /// Operation finished: no late event may publish again.
    public func invalidate() {
        lock.lock()
        accepting = false
        generation &+= 1
        pending = nil
        lock.unlock()
    }
}
