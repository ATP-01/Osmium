import SwiftUI

public struct RecoveryBannerView: View {
    private let journals: [WriteTransactionJournal]
    private let onSelect: (WriteTransactionJournal) -> Void

    public init(
        journals: [WriteTransactionJournal],
        onSelect: @escaping (WriteTransactionJournal) -> Void
    ) {
        self.journals = journals
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text("recovery.banner.title")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                StatusBadge(LocalizedStringKey("\(journals.count)"), tone: .critical)
            }

            ForEach(journals) { journal in
                Button {
                    onSelect(journal)
                } label: {
                    HStack(spacing: 10) {
                        Text(journal.relativePath)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Text("recovery.action.resolve")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    Text(String(
                        format: NSLocalizedString("recovery.a11y.resolve_file", comment: ""),
                        journal.relativePath
                    ))
                )
            }
        }
        .padding(.vertical, 4)
    }
}
