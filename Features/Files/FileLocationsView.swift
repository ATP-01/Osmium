import SwiftUI

/// Files tab root: every place Osmium can open, privileged directories
/// included, each with its absolute path and a real probe result. This is
/// deliberately not the Documents browser reskinned — Documents is one
/// location among the rest.
public struct FileLocationsView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var model: FileLocationsModel

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
        let model = FileLocationsModel(
            documentsRootURL: container.documentsRootURL,
            appGroupIdentifier: container.appGroupIdentifier
        )
        model.probeCache = .shared
        self._model = State(initialValue: model)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if model.allPrivilegedUnavailable {
                    privilegedUnavailableBanner
                }
                locationSection(
                    titleKey: "files.locations.section.sandbox",
                    locations: model.locations.filter { !$0.access.isPrivileged }
                )
                locationSection(
                    titleKey: "files.locations.section.privileged",
                    locations: model.locations.filter { $0.access.isPrivileged }
                )
                Text("files.locations.footer")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("files.locations.list")
        .navigationTitle("tab.files")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.probeAll(force: true) }
                } label: {
                    if model.isProbing {
                        ProgressView()
                    } else {
                        Label("files.locations.reprobe", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(model.isProbing)
                .accessibilityIdentifier("files.locations.reprobe")
            }
        }
        .task {
            // Cache TTL + single-flight prevent re-hammering; the old
            // isEmpty guard made stale verdicts immortal per model.
            await model.probeAll()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("files.locations.title")
                .font(.title2.weight(.bold))
            Text("files.locations.subtitle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// Shown only when every privileged probe really failed. The common
    /// cause on a certificate install is a bundle ID that does not match
    /// the certificate's application-identifier, which leaves the
    /// privileged route ungranted; say so instead of pretending access.
    private var privilegedUnavailableBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("files.locations.unavailable.title")
                    .font(.headline)
                Text("files.locations.unavailable.message")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.orange.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .accessibilityIdentifier("files.locations.unavailableBanner")
    }

    @ViewBuilder
    private func locationSection(titleKey: String, locations: [FileLocation]) -> some View {
        if !locations.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(LocalizedStringKey(titleKey))
                    .font(.headline)
                    .foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    ForEach(locations) { location in
                        locationCard(location)
                    }
                }
            }
        }
    }

    private func locationCard(_ location: FileLocation) -> some View {
        Button {
            open(location)
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: location.systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(
                        location.access.isPrivileged ? Color.purple : Color.blue,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey(location.titleKey))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(location.displayPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    probeLine(for: location)
                }

                Spacer(minLength: 0)

                if !FileLocationsModel.structurallyUnavailableIDs.contains(location.id) {
                    Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)
                    .accessibilityHidden(true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(FileLocationsModel.structurallyUnavailableIDs.contains(location.id))
        .accessibilityIdentifier("files.location.\(location.id)")
    }

    @ViewBuilder
    private func probeLine(for location: FileLocation) -> some View {
        switch model.probes[location.id] ?? .notProbed {
        case .notProbed:
            badge("files.locations.probe.not_probed", tone: .neutral)
        case .probing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("files.locations.probe.probing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .available(let routeName, let writable, let entryCount):
            HStack(spacing: 6) {
                badge(
                    writable
                        ? "files.locations.probe.readable_writable"
                        : "files.locations.probe.readable",
                    tone: .positive
                )
                if let routeName {
                    Text(routeName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(
                    String(
                        format: NSLocalizedString("files.folder.items_count", comment: ""),
                        entryCount
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        case .partial(let message):
            VStack(alignment: .leading, spacing: 2) {
                badge("files.locations.probe.partial", tone: .neutral)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        case .unverified(let message):
            VStack(alignment: .leading, spacing: 2) {
                badge("files.locations.probe.unverified", tone: .neutral)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        case .unavailable(let message):
            VStack(alignment: .leading, spacing: 2) {
                badge("files.locations.probe.unavailable", tone: .critical)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
    }

    private func badge(_ titleKey: String, tone: StatusTone) -> some View {
        Text(LocalizedStringKey(titleKey))
            .font(.caption.weight(.semibold))
            .foregroundStyle(tone.foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.backgroundColor, in: Capsule())
    }

    private func open(_ location: FileLocation) {
        // Structurally unavailable roots have no grant to acquire;
        // tapping must not re-hammer the daemon for a known refusal.
        guard !FileLocationsModel.structurallyUnavailableIDs.contains(location.id)
        else { return }
        switch location.access {
        case .documents:
            router.push(.fileDirectory(relativePath: ""), in: .files)
        case .privateDirectory, .passes, .appGroup:
            router.push(
                .privilegedDirectory(access: location.access, path: location.displayPath),
                in: .files
            )
        }
    }
}
