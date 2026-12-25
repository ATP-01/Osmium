import SwiftUI

public struct StatusBadge: View {
    private let title: LocalizedStringKey
    private let systemImage: String?
    private let tone: StatusTone

    public init(
        _ title: LocalizedStringKey,
        systemImage: String? = nil,
        tone: StatusTone = .neutral
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tone = tone
    }

    public var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tone.foregroundColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tone.backgroundColor, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

public extension StatusBadge {
    static func forTaskState(_ state: TaskState) -> StatusBadge {
        switch state {
        case .queued:
            return StatusBadge("task.state.queued", systemImage: "clock", tone: .neutral)
        case .running:
            return StatusBadge("task.state.running", systemImage: "arrow.triangle.2.circlepath", tone: .accent)
        case .completed:
            return StatusBadge("task.state.completed", systemImage: "checkmark.circle.fill", tone: .positive)
        case .failed:
            return StatusBadge("task.state.failed", systemImage: "xmark.circle.fill", tone: .critical)
        case .cancelled:
            return StatusBadge("task.state.cancelled", systemImage: "slash.circle", tone: .warning)
        case .blockedForManualResolution:
            return StatusBadge("task.state.blocked", systemImage: "exclamationmark.triangle.fill", tone: .critical)
        }
    }

    static func forTransactionPhase(_ phase: TransactionPhase) -> StatusBadge {
        switch phase {
        case .prepared:
            return StatusBadge("tx.phase.prepared", tone: .neutral)
        case .writing:
            return StatusBadge("tx.phase.writing", tone: .accent)
        case .verifying:
            return StatusBadge("tx.phase.verifying", tone: .accent)
        case .rollingBack:
            return StatusBadge("tx.phase.rolling_back", tone: .warning)
        case .completed:
            return StatusBadge("tx.phase.completed", tone: .positive)
        case .failed:
            return StatusBadge("tx.phase.failed", tone: .critical)
        }
    }

    static func forVersionDirection(_ direction: VersionDirection) -> StatusBadge {
        switch direction {
        case .preWriteBackup:
            return StatusBadge("version.direction.pre_write_backup", tone: .neutral)
        case .postWriteCommit:
            return StatusBadge("version.direction.post_write_commit", tone: .positive)
        case .preRestoreBackup:
            return StatusBadge("version.direction.pre_restore_backup", tone: .neutral)
        case .restoreCommit:
            return StatusBadge("version.direction.restore_commit", tone: .accent)
        case .recoveryCommit:
            return StatusBadge("version.direction.recovery_commit", tone: .accent)
        case .manualResolution:
            return StatusBadge("version.direction.manual_resolution", tone: .warning)
        }
    }
}
