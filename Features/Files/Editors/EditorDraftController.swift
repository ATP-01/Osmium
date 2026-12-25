import Foundation
import Observation

/// Page-local draft/commit controller shared by every editing mode.
///
/// An edit never reaches the device until Apply. Apply runs the real engine, then reopens
/// and verifies the target; only then does the baseline move. A failure keeps the draft
/// and surfaces the engine's own reason, with retry and discard still available.
@MainActor
@Observable
public final class EditorDraftController {
    public private(set) var isApplying = false
    public private(set) var isDirty = false
    public private(set) var appliedCount = 0
    public var failureMessage: String?
    public var successMessage: String?
    public private(set) var lastReceipt: EditorCommitReceipt?
    private var revision = 0

    public init() {}

    public var canApply: Bool { isDirty && !isApplying }

    public func reset() {
        isDirty = false
        appliedCount = 0
        failureMessage = nil
        successMessage = nil
        lastReceipt = nil
        isApplying = false
        revision = 0
    }

    public func markBaseline() {
        isDirty = false
    }

    public func markDraftChanged() {
        revision += 1
        isDirty = true
        failureMessage = nil
        successMessage = nil
    }

    public func noteFailure(_ error: Error) {
        failureMessage = editorErrorText(error)
        successMessage = nil
    }

    /// Runs one real commit. `commit` performs the engine write and returns the verified
    /// receipt; `reopen` re-reads the committed target and throws if it does not match.
    /// A commit failure keeps the draft for retry; a reopen failure after a
    /// successful commit moves the baseline and reports saved-but-not-reopened.
    public func commit(
        _ commit: @MainActor () async throws -> EditorCommitReceipt?,
        reopen: @MainActor () async throws -> Void = {}
    ) async {
        guard canApply else { return }
        let submittedRevision = revision
        isApplying = true
        failureMessage = nil
        successMessage = nil
        defer { isApplying = false }

        let receipt: EditorCommitReceipt?
        do {
            receipt = try await commit()
        } catch {
            failureMessage = editorErrorText(error)
            return
        }
        // The write landed and was verified by the engine. A reopen
        // failure after this point must not trap the draft as dirty:
        // retrying would re-apply against a moved generation and fail
        // with generationChanged forever.
        lastReceipt = receipt
        isDirty = revision != submittedRevision
        appliedCount += 1
        do {
            try await reopen()
            successMessage = editorVerifiedText(receipt)
        } catch {
            failureMessage = String(
                format: NSLocalizedString(
                    "editor.commit.saved_reopen_failed",
                    comment: ""
                ),
                editorErrorText(error)
            )
        }
    }
}

public func editorErrorText(_ error: Error) -> String {
    if let localized = error as? LocalizedError, let description = localized.errorDescription {
        return description
    }
    return error.localizedDescription
}

public func editorVerifiedText(_ receipt: EditorCommitReceipt?) -> String {
    guard let receipt else {
        return NSLocalizedString("editor.commit.verified_no_receipt", comment: "")
    }
    let template = NSLocalizedString("editor.commit.verified", comment: "")
    return String(
        format: template,
        HashFormatter.short(receipt.verifiedHash),
        ByteFormatter.format(receipt.verifiedBytes)
    )
}
