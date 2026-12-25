// SPDX-License-Identifier: GPL-3.0-only
import Foundation

// MARK: - Authorization Availability

public struct MediaAuthorizationState: Sendable, Hashable {
    public let rootProviderConnected: Bool
    public let captureProviderConnected: Bool
    public let rootReason: String?
    public let captureReason: String?

    public init(
        rootProviderConnected: Bool,
        captureProviderConnected: Bool,
        rootReason: String? = nil,
        captureReason: String? = nil
    ) {
        self.rootProviderConnected = rootProviderConnected
        self.captureProviderConnected = captureProviderConnected
        self.rootReason = rootReason
        self.captureReason = captureReason
    }

    public var canTouchPrivateTargets: Bool { rootProviderConnected }
    public var canCaptureLive: Bool { captureProviderConnected }
}

// MARK: - Page-Local Drafts

/// Every switch, edit, and import on a media page becomes a page-local draft.
/// Nothing is written to a device until the user taps Apply.

public extension CapturedNotificationSound {
    /// Identifier safe for accessibility identifiers and file names.
    /// `id` joins bundle and filename with NUL, which UI layers cannot use.
    var stableIdentifier: String {
        let cleanedBundle = bundleID.replacingOccurrences(of: "/", with: "_")
        let cleanedName = identityFilename.replacingOccurrences(of: "/", with: "_")
        return "\(cleanedBundle)--\(cleanedName)"
    }
}

public extension AppSoundEntry {
    /// Identifier safe for accessibility identifiers.
    /// `id` embeds the container-relative path with slashes.
    var stableIdentifier: String {
        let prefix = group.map { $0.replacingOccurrences(of: "/", with: "_") + "--" } ?? ""
        return prefix + path.replacingOccurrences(of: "/", with: "_")
    }
}

// MARK: - Apply Outcome

public enum MediaApplyOutcome: Sendable, Hashable {
    case applied(summary: String, affectedPaths: [String])
    case nothingToApply
    case failed(reason: String)

    public var isSuccess: Bool {
        if case .applied = self { return true }
        return false
    }

    public var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

/// Aggregated result of submitting every operation in one page draft.
public struct MediaApplyResult: Sendable, Hashable {
    public let steps: [MediaApplyStep]
    public let attemptedAt: Date

    public init(steps: [MediaApplyStep], attemptedAt: Date = Date()) {
        self.steps = steps
        self.attemptedAt = attemptedAt
    }

    public var succeededCount: Int { steps.filter(\.outcome.isSuccess).count }
    public var failedSteps: [MediaApplyStep] { steps.filter { $0.outcome.failureReason != nil } }

    public var verified: Bool {
        !steps.isEmpty && failedSteps.isEmpty
    }

    public var failureReasons: [String] {
        failedSteps.compactMap { step in
            step.outcome.failureReason.map { "\(step.title)：\($0)" }
        }
    }
}

public struct MediaApplyStep: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let outcome: MediaApplyOutcome

    public init(id: String, title: String, outcome: MediaApplyOutcome) {
        self.id = id
        self.title = title
        self.outcome = outcome
    }
}

// MARK: - Receipt Formatting

public enum MediaReceiptSummary {
    /// Builds a success sentence only from an engine receipt/result that carries
    /// `verified == true`. Anything unverified is reported as a failure.
    public static func verified(_ receipt: MediaTransactionReceipt, fileCount: Int) -> MediaApplyOutcome {
        guard receipt.verified else {
            return .failed(reason: NSLocalizedString("media.apply.unverified", comment: ""))
        }
        return .applied(
            summary: String(
                format: NSLocalizedString("media.apply.verified_files", comment: ""),
                fileCount
            ),
            affectedPaths: receipt.affectedPaths
        )
    }

    public static func verified(_ result: LaunchArtworkCommitResult) -> MediaApplyOutcome {
        guard result.receipt.verified else {
            return .failed(reason: NSLocalizedString("media.apply.unverified", comment: ""))
        }
        return .applied(
            summary: String(
                format: NSLocalizedString("media.apply.verified_slots", comment: ""),
                result.updatedSlotCount
            ),
            affectedPaths: result.receipt.affectedPaths
        )
    }

    public static func verified(_ report: PasscodeKeypadReport) -> MediaApplyOutcome {
        guard report.receipt.verified else {
            return .failed(reason: NSLocalizedString("media.apply.unverified", comment: ""))
        }
        return .applied(
            summary: String(
                format: NSLocalizedString("media.apply.verified_files", comment: ""),
                report.fileCount
            ),
            affectedPaths: report.receipt.affectedPaths
        )
    }

    public static func verified(_ report: DialerCommitReport) -> MediaApplyOutcome {
        guard report.receipt.verified else {
            return .failed(reason: NSLocalizedString("media.apply.unverified", comment: ""))
        }
        return .applied(
            summary: String(
                format: NSLocalizedString("media.apply.verified_files", comment: ""),
                report.fileCount
            ),
            affectedPaths: report.receipt.affectedPaths
        )
    }

    /// Maps an engine error to a failure outcome that keeps the real reason.
    public static func failure(_ error: Error) -> MediaApplyOutcome {
        .failed(reason: MediaErrorText.describe(error))
    }
}
