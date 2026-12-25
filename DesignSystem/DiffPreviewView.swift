import SwiftUI

public struct DiffPreviewView: View {
    private let diff: TextDiff

    public init(diff: TextDiff) {
        self.diff = diff
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if diff.isNewFile {
                    StatusBadge("diff.new_file", systemImage: "doc.badge.plus", tone: .positive)
                } else {
                    StatusBadge(
                        LocalizedStringKey("+\(diff.addedCount)"),
                        tone: diff.addedCount > 0 ? .positive : .neutral
                    )
                    StatusBadge(
                        LocalizedStringKey("-\(diff.removedCount)"),
                        tone: diff.removedCount > 0 ? .critical : .neutral
                    )
                }
                Spacer()
                Text("\(ByteFormatter.format(diff.beforeBytes)) -> \(ByteFormatter.format(diff.afterBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                hashRow(label: "diff.before_sha", hash: HashFormatter.short(diff.beforeHash))
                hashRow(label: "diff.after_sha", hash: HashFormatter.short(diff.afterHash))
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if diff.lines.isEmpty {
                        Text("diff.empty_content")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(12)
                    } else {
                        ForEach(diff.lines) { line in
                            diffRow(line)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 160, maxHeight: 340)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func hashRow(label: LocalizedStringKey, hash: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(hash)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    private func diffRow(_ line: DiffLine) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(marker(for: line.kind))
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(markerColor(for: line.kind))
                .frame(width: 14, alignment: .center)

            Text(lineNumberText(for: line))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)

            Text(line.text.isEmpty ? " " : line.text)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(rowBackground(for: line.kind))
    }

    private func marker(for kind: DiffLineKind) -> String {
        switch kind {
        case .unchanged: return " "
        case .removed: return "-"
        case .added: return "+"
        }
    }

    private func markerColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .unchanged: return .secondary
        case .removed: return .red
        case .added: return .green
        }
    }

    private func rowBackground(for kind: DiffLineKind) -> Color {
        switch kind {
        case .unchanged: return .clear
        case .removed: return Color.red.opacity(0.12)
        case .added: return Color.green.opacity(0.12)
        }
    }

    private func lineNumberText(for line: DiffLine) -> String {
        if let n = line.newLineNumber {
            return "\(n)"
        }
        if let o = line.oldLineNumber {
            return "\(o)"
        }
        return ""
    }
}
