import SwiftUI

/// Top-of-Home privileged access status. The check is a real engine
/// acquisition; when it fails the banner says plainly that the app must be
/// reinstalled with the certificate's bundle ID as the app bundle ID, and
/// shows the current bundle ID for comparison.
public struct PrivilegedAccessBanner: View {
    @State private var model: PrivilegedAccessModel
    private let refreshToken: Int
    private let onReprobe: (() -> Void)?

    public init(
        documentsRootURL: URL,
        refreshToken: Int = 0,
        onReprobe: (() -> Void)? = nil
    ) {
        let model = PrivilegedAccessModel(documentsRootURL: documentsRootURL)
        model.probeCache = .shared
        self._model = State(initialValue: model)
        self.refreshToken = refreshToken
        self.onReprobe = onReprobe
    }

    private var checkingText: String {
        guard let progress = model.progress else {
            return NSLocalizedString("home.access.checking", comment: "")
        }
        if progress.waitingForTurn {
            return NSLocalizedString(
                "home.access.checking.waiting", comment: "")
        }
        if let title = progress.currentTitle {
            return String(
                format: NSLocalizedString(
                    "home.access.checking.area_format", comment: ""),
                title)
        }
        return NSLocalizedString("home.access.checking", comment: "")
    }

    public var body: some View {
        Group {
            switch model.state {
            case .checking:
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        if model.progress?.waitingForTurn != false {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(checkingText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if let progress = model.progress,
                           !progress.waitingForTurn {
                            Text("\(progress.completed) / \(progress.total)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let progress = model.progress,
                       !progress.waitingForTurn, progress.total > 0 {
                        ProgressView(
                            value: Double(progress.completed),
                            total: Double(progress.total))
                    }
                }
                .accessibilityIdentifier("home.access.checking")
            case .granted(let routeName):
                HStack(spacing: 10) {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(
                        String(
                            format: NSLocalizedString("home.access.granted", comment: ""),
                            routeName
                        )
                    )
                    .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        onReprobe?(); Task { await model.check(force: true) }
                    } label: {
                        Text("files.locations.reprobe")
                            .font(.subheadline)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("files.locations.reprobe"))
                }
                .accessibilityIdentifier("home.access.granted")
            case .partial(let grantedAreas, let reachableAreas, let deniedAreas, let unverifiedAreas, let previouslyVerifiedAreas):
                VStack(alignment: .leading, spacing: 8) {
                    Label("home.access.partial.title", systemImage: "lock.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("home.access.partial.message")
                        .font(.subheadline)
                    if !grantedAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.granted_format", comment: ""),
                                grantedAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !reachableAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.reachable_format", comment: ""),
                                reachableAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !deniedAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.denied_format", comment: ""),
                                deniedAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !unverifiedAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.unverified_format", comment: ""),
                                unverifiedAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !previouslyVerifiedAreas.isEmpty {
                        // Last read verified, not rechecked this
                        // round (Med5): neither granted nor "not
                        // verified yet".
                        Text(
                            NSLocalizedString("home.access.previously_verified", comment: "")
                                + previouslyVerifiedAreas.joined(separator: ", ")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("home.access.previouslyVerified")
                    }
                    Button("files.locations.reprobe") {
                        onReprobe?(); Task { await model.check(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
                .accessibilityIdentifier("home.access.partial")
            case .unverified(let deniedAreas, let unverifiedAreas, let previouslyVerifiedAreas, let message):
                VStack(alignment: .leading, spacing: 8) {
                    Label("home.access.unverified.title", systemImage: "lock.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("home.access.unverified.message")
                        .font(.subheadline)
                    if !deniedAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.denied_format", comment: ""),
                                deniedAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !unverifiedAreas.isEmpty {
                        Text(
                            String(
                                format: NSLocalizedString("home.access.partial.unverified_format", comment: ""),
                                unverifiedAreas.joined(separator: ", ")
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !previouslyVerifiedAreas.isEmpty {
                        Text(
                            NSLocalizedString("home.access.previously_verified", comment: "")
                                + previouslyVerifiedAreas.joined(separator: ", ")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("home.access.previouslyVerified")
                    }
                    if !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Button("files.locations.reprobe") {
                        onReprobe?(); Task { await model.check(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
                .accessibilityIdentifier("home.access.unverified")
            case .notGranted(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Label("home.access.not_granted.title", systemImage: "lock.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("home.access.not_granted.message")
                        .font(.subheadline)
                    LabeledContent("home.access.current_bundle_id") {
                        Text(Bundle.main.bundleIdentifier ?? "—")
                            .font(.subheadline.monospaced())
                            .textSelection(.enabled)
                    }
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let lastLogLine = model.lastLogLine {
                        Text(lastLogLine)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Button("files.locations.reprobe") {
                        onReprobe?(); Task { await model.check(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
                .accessibilityIdentifier("home.access.notGranted")
            }
        }
        .task {
            await model.check()
        }
        .onChange(of: refreshToken) { _, token in
            if token > 0 { Task { await model.check(force: true) } }
        }
    }
}
