// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Shared chrome for the two media pages: authorization banner, draft summary,
/// and verified apply results. Nothing here writes to a device.
public struct MediaAuthorizationBanner: View {
    private let state: MediaAuthorizationState

    public init(state: MediaAuthorizationState) {
        self.state = state
    }

    private var badgeTitle: LocalizedStringKey {
        state.canTouchPrivateTargets
            ? LocalizedStringKey("media.authorization.connected")
            : LocalizedStringKey("media.authorization.unavailable")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: state.canTouchPrivateTargets ? "lock.open.fill" : "lock.fill")
                    .foregroundStyle(state.canTouchPrivateTargets ? .green : .orange)
                    .accessibilityHidden(true)
                Text("media.authorization.title")
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 4)
                StatusBadge(
                    badgeTitle,
                    systemImage: state.canTouchPrivateTargets ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tone: state.canTouchPrivateTargets ? .positive : .warning
                )
            }

            if let reason = state.rootReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("media.authorizationBanner")
    }
}

/// Shown when a media page has staged drafts that are not yet written to the device.
public struct MediaDraftSummaryRow: View {
    private let pendingCount: Int
    private let canApply: Bool
    private let isApplying: Bool
    /// Whether making a change can actually light up Apply (false
    /// without system access permission; the authorization banner
    /// already explains that state, so the hint must not promise).
    private let applyWillLightUp: Bool
    private let onDiscard: () -> Void

    public init(
        pendingCount: Int,
        canApply: Bool,
        isApplying: Bool,
        applyWillLightUp: Bool,
        onDiscard: @escaping () -> Void
    ) {
        self.pendingCount = pendingCount
        self.canApply = canApply
        self.isApplying = isApplying
        self.applyWillLightUp = applyWillLightUp
        self.onDiscard = onDiscard
    }

    private var pendingText: String {
        String(format: NSLocalizedString("media.draft.pending_count", comment: ""), pendingCount)
    }

    private var noneText: String {
        NSLocalizedString("media.draft.none", comment: "")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: pendingCount > 0 ? "tray.full.fill" : "tray")
                    .foregroundStyle(pendingCount > 0 ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                Text(pendingCount > 0 ? pendingText : noneText)
                    .font(.footnote.weight(.medium))
                Spacer(minLength: 4)
            }

            if pendingCount == 0 && !isApplying && applyWillLightUp {
                Text("media.apply.hint_no_changes")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("media.apply.hintNoChanges")
            }

            if pendingCount > 0 {
                Text("media.draft.footer")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !canApply {
                    Text("media.draft.apply_disabled")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("media.draft.applyDisabled")
                }

                Button(role: .destructive) {
                    onDiscard()
                } label: {
                    Label("media.draft.discard_all", systemImage: "trash")
                }
                .disabled(isApplying)
                .accessibilityIdentifier("media.draft.discardButton")
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("media.draft.summary")
    }
}

/// Renders the engine result of the last Apply. Success appears only when the
/// engine receipt reports `verified == true`.
public struct MediaApplyResultView: View {
    private let result: MediaApplyResult

    public init(result: MediaApplyResult) {
        self.result = result
    }

    private var headlineKey: String {
        result.verified ? "media.apply.result_success" : "media.apply.result_failed"
    }

    private func detailText(for step: MediaApplyStep) -> String {
        switch step.outcome {
        case .applied(let summary, _):
            return summary
        case .nothingToApply:
            return NSLocalizedString("media.apply.nothing", comment: "")
        case .failed(let reason):
            return reason
        }
    }

    private func detailColor(for step: MediaApplyStep) -> Color {
        switch step.outcome {
        case .applied:
            return .green
        case .nothingToApply:
            return .secondary
        case .failed:
            return .red
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: result.verified ? "checkmark.seal.fill" : "xmark.seal.fill")
                    .foregroundStyle(result.verified ? .green : .red)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(headlineKey))
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 4)
                Text(result.attemptedAt, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ForEach(result.steps) { step in
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.title)
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)

                    Text(detailText(for: step))
                        .font(.caption)
                        .foregroundStyle(detailColor(for: step))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("media.apply.result")
    }
}

/// Section wrapper that shows a concrete reason whenever a device-backed
/// capability is unavailable, instead of pretending it works.
public struct MediaUnavailableRow: View {
    private let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(reason)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("media.unavailableRow")
    }
}

/// A staged draft badge used on list rows.
public struct MediaStagedBadge: View {
    private let titleKey: LocalizedStringKey

    public init(_ titleKey: LocalizedStringKey) {
        self.titleKey = titleKey
    }

    public var body: some View {
        StatusBadge(titleKey, systemImage: "pencil.circle.fill", tone: .accent)
    }
}
