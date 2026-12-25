import SwiftUI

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

public struct BackendActionAlertModifier: ViewModifier {
    @Binding var message: String?

    public func body(content: Content) -> some View {
        content.alert(
            "draft.backend_unavailable.title",
            isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) {
                message = nil
            }
        } message: {
            Text(message ?? NSLocalizedString("draft.backend_unavailable.default_message", comment: ""))
        }
    }
}

public extension View {
    func backendUnavailableAlert(message: Binding<String?>) -> some View {
        modifier(BackendActionAlertModifier(message: message))
    }
}
