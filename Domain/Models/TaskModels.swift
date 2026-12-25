import Foundation

public enum TaskKind: String, Codable, Sendable, Hashable, CaseIterable {
    case safeWrite
    case restoreVersion
    case recoveryScan
    case manualRecovery
}

public enum TaskState: String, Codable, Sendable, Hashable, CaseIterable {
    case queued
    case running
    case completed
    case failed
    case cancelled
    case blockedForManualResolution

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .queued, .running, .blockedForManualResolution:
            return false
        }
    }
}

public enum StepStatus: String, Codable, Sendable, Hashable {
    case pending
    case running
    case completed
    case failed
    case skipped
}

public struct TaskStep: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let taskID: UUID
    public let seq: Int
    public let name: String
    public var status: StepStatus
    public var beforeHash: String?
    public var afterHash: String?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var detail: String?

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        seq: Int,
        name: String,
        status: StepStatus = .pending,
        beforeHash: String? = nil,
        afterHash: String? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        detail: String? = nil
    ) {
        self.id = id
        self.taskID = taskID
        self.seq = seq
        self.name = name
        self.status = status
        self.beforeHash = beforeHash
        self.afterHash = afterHash
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.detail = detail
    }
}

public struct TaskRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let parentID: UUID?
    public let idempotencyKey: String
    public let kind: TaskKind
    public let assetID: String
    public let title: String
    public var state: TaskState
    public let planHash: String
    public var checkpoint: String?
    public var steps: [TaskStep]
    public let createdAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    public var resultVersionID: UUID?
    public var transactionID: UUID?
    public var errorSummary: String?
    public var isCancellable: Bool

    public init(
        id: UUID = UUID(),
        parentID: UUID? = nil,
        idempotencyKey: String,
        kind: TaskKind,
        assetID: String,
        title: String,
        state: TaskState = .queued,
        planHash: String,
        checkpoint: String? = nil,
        steps: [TaskStep] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        completedAt: Date? = nil,
        resultVersionID: UUID? = nil,
        transactionID: UUID? = nil,
        errorSummary: String? = nil,
        isCancellable: Bool = true
    ) {
        self.id = id
        self.parentID = parentID
        self.idempotencyKey = idempotencyKey
        self.kind = kind
        self.assetID = assetID
        self.title = title
        self.state = state
        self.planHash = planHash
        self.checkpoint = checkpoint
        self.steps = steps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.resultVersionID = resultVersionID
        self.transactionID = transactionID
        self.errorSummary = errorSummary
        self.isCancellable = isCancellable
    }

    public var completedStepCount: Int {
        steps.filter { $0.status == .completed }.count
    }

    public var progressFraction: Double {
        guard !steps.isEmpty else {
            return state == .completed ? 1.0 : 0.0
        }
        return Double(completedStepCount) / Double(steps.count)
    }
}
