import Foundation
import SwiftUI

/// True when the user cancelled a picker/exporter or the task was
/// cancelled: not a failure, never worth an "operation failed" popup.
public func isUserCancelledError(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    let nsError = error as NSError
    return nsError.domain == NSCocoaErrorDomain
        && nsError.code == CocoaError.Code.userCancelled.rawValue
}

public struct DraftModeNoticeRow: View {
    public init() {}

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
                .padding(.top, 2)
                .accessibilityHidden(true)

            Text("draft.notice.local_only")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}

/// Honest failure popup: a failure (tapped action, or an authorized
/// page load — those alert on entry by design, unauthorized loads
/// are suppressed at the call site) says so in an alert with the
/// real reason, not only in inline text the user may never scroll
/// to. Dismissing clears only the alert binding; pages mirror their
/// model failure into a local alert state so the inline error stays
/// on the page after the popup is dismissed. A second failure that
/// lands while one is presented queues behind it instead of
/// overwriting it unseen.
public struct FailureAlertModifier: ViewModifier {
    @Binding var message: String?
    var titleKey: LocalizedStringKey = "common.operation_failed"
    @State private var presented: String?
    @State private var queued: [String] = []
    // Bumped when pending failures are cleared, so a presentation
    // task scheduled for a cleared failure cannot present a newer
    // failure ahead of its own dismissal delay.
    @State private var queueGeneration = 0

    private var alertPending: Bool {
        presented != nil
            || !(message?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public func body(content: Content) -> some View {
        content
            // Block content taps while a failure is pending
            // presentation or presented: opening a sheet/dialog/
            // importer inside the 600ms delay would let the alert
            // present underneath it and stick the queue. This
            // reaches only the content subtree — toolbar/nav/tab
            // controls are hosted outside it, so hosts must gate
            // their cover-opening toolbar actions on the same
            // pending state. The alert itself presents outside
            // the subtree, so its OK stays tappable.
            .allowsHitTesting(!alertPending)
            // Hit-testing alone does not stop VoiceOver / Full
            // Keyboard Access activation, which could open a
            // cover over the pending alert; disabled does. The
            // alert presents outside this subtree, so its OK
            // stays activatable.
            .disabled(alertPending)
            .alert(
                titleKey,
                isPresented: Binding(
                    get: { presented != nil },
                    set: { if !$0 { dismissPresented() } }
                )
            ) {
                // Empty action on purpose: dismissal runs through
                // the isPresented binding setter exactly once, which
                // advances the queue. Also dismissing here would
                // double-fire and eat the next queued failure.
                Button("common.ok", role: .cancel) {}
            } message: {
                Text(presented ?? "")
            }
            .onChange(of: message, initial: true) { _, newValue in
                guard let newValue,
                    !newValue.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
                else {
                    // Cleared before presentation: drop pending
                    // failures instead of alerting stale ones. A
                    // clear from dismissPresented runs with the next
                    // queued failure already presented, so the queue
                    // survives it.
                    if presented == nil {
                        queued.removeAll()
                        queueGeneration += 1
                    }
                    return
                }
                if presented != newValue, !queued.contains(newValue) {
                    queued.append(newValue)
                }
                // Present after a beat: failures often land while a
                // sheet or importer is still dismissing, and an
                // alert raised under it can be lost with the binding
                // stuck non-nil.
                let scheduled = newValue
                let generation = queueGeneration
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    if presented == nil,
                        generation == queueGeneration,
                        queued.first == scheduled {
                        presented = queued.removeFirst()
                    }
                }
            }
    }

    private func dismissPresented() {
        let dismissed = presented
        // Only clear the binding when it still holds the failure
        // being dismissed; a newer failure queued behind it must
        // survive and present next.
        if message == dismissed { message = nil }
        presented = queued.isEmpty ? nil : queued.removeFirst()
    }
}

public extension View {
    func failureAlert(message: Binding<String?>) -> some View {
        modifier(FailureAlertModifier(message: message))
    }

}
