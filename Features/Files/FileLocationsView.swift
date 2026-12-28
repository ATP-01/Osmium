import SwiftUI

/// Every place Osmium can open, privileged directories included, each
/// with its absolute path and a real probe result. This is deliberately
/// not the Documents browser reskinned — Documents is one location
/// among the rest. Since 0.3.3 this is the Home tab body below the
/// access-detection banner (Home keeps only the banner, Files
/// content moves under it, the Files tab goes away).
public struct FileLocationsView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var model: FileLocationsModel
    @State private var bannerRefreshToken = 0
    @State private var showRespringConfirmation = false
    @State private var showNeoSpring = false
    @State private var respringPresentTask: Task<Void, Never>?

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
                homeBanner
                respringCard
                if model.allPrivilegedUnavailable {
                    privilegedUnavailableBanner
                }
                locationSection(
                    titleKey: "files.locations.section.sandbox",
                    locations: model.locations.filter { !$0.access.isPrivileged }
                )
                if model.isProbing, let progress = model.probeProgress {
                    probeProgressRow(progress)
                }
                locationSection(
                    titleKey: "files.locations.section.privileged",
                    locations: model.locations.filter { $0.access.isPrivileged }
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("files.locations.list")
        .navigationTitle("Osmium")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    // One refresh drives both scopes (serialized by
                    // the probe-turn chain) so banner and rows can
                    // not contradict for a TTL (stage 9).
                    bannerRefreshToken += 1
                    Task { await model.probeAll(force: true) }
                    // Local state too: error/recovery banners must
                    // not lag a manual refresh (stage 10). Local
                    // reads only, no daemon acquire.
                    Task { await container.refreshAll() }
                } label: {
                    if model.isProbing {
                        ProgressView()
                    } else {
                        Text("common.refresh")
                    }
                }
                .disabled(model.isProbing)
                .accessibilityLabel(Text("common.refresh"))
                .accessibilityIdentifier("files.locations.reprobe")
            }
        }
        .task {
            // Cache TTL + single-flight prevent re-hammering; the old
            // isEmpty guard made stale verdicts immortal per model.
            await model.probeAll()
        }
    }

    /// The one Home element kept above Files: the access-detection
    /// box. Blocked-recovery entry stays reachable here too — it only
    /// appears while a journal is blocked, and hiding it would strand
    /// manual recovery with no entry point.
    private var homeBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            PrivilegedAccessBanner(
                documentsRootURL: container.documentsRootURL,
                refreshToken: bannerRefreshToken,
                onReprobe: { Task { await model.probeAll(force: true) } }
            )
            ForEach(container.displayErrorMessages, id: \.self) { error in
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("home.containerError")
            }
            if !container.blockedJournals.isEmpty {
                RecoveryBannerView(journals: container.blockedJournals) { journal in
                    container.selectedRecoveryJournal = journal
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.accessBanner")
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

    /// 重启 SpringBoard (0.3.6): confirm first, then NeoSpring
    /// WebKit respring full-screen. The SBSRelaunchAction route was
    /// silently ignored on a certificate-signed install (device
    /// 2026-12-27); NeoSpring needs no entitlement and shows an
    /// honest timeout state if the technique does not take.
    private var respringCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                showRespringConfirmation = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(
                            Color.orange,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("home.respring.title")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.respring")
        }
        .fullScreenCover(isPresented: $showNeoSpring) {
            NeoSpringView()
        }
        .onDisappear {
            respringPresentTask?.cancel()
            respringPresentTask = nil
        }
        .confirmationDialog(
            "home.respring.confirm.title",
            isPresented: $showRespringConfirmation,
            titleVisibility: .visible
        ) {
            Button("home.respring.title", role: .destructive) {
                // Presenting the full-screen cover in the same runloop
                // turn that dismisses this dialog drops the cover
                // (same conflict presentAfterSourceDialog in
                // HomeIconsModuleView works around). Wait out the
                // dismissal, then present only if nothing else — a
                // re-opened confirmation, an already-shown cover —
                // has claimed the presentation meanwhile.
                respringPresentTask?.cancel()
                respringPresentTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled,
                          !showRespringConfirmation,
                          !showNeoSpring else { return }
                    showNeoSpring = true
                }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("home.respring.confirm.message")
        }
    }


    private func probeProgressRow(_ progress: ProbeProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if progress.waitingForTurn {
                    ProgressView()
                        .controlSize(.small)
                    Text("files.locations.probe.waiting")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    // No current title yet (first frame / empty
                    // list): plain probing text, never a
                    // trailing empty colon.
                    Text(progress.currentTitle.map {
                        String(
                            format: NSLocalizedString(
                                "files.locations.probe.progress_format",
                                comment: ""),
                            $0)
                    } ?? NSLocalizedString(
                        "files.locations.probe.probing",
                        comment: ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("\(progress.completed) / \(progress.total)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !progress.waitingForTurn, progress.total > 0 {
                ProgressView(
                    value: Double(progress.completed),
                    total: Double(progress.total))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .accessibilityIdentifier("files.locations.probeProgress")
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
        // Yuhao 0.3.10: installed-apps opens the data
        // containers directly (LS list unavailable), so its
        // badge mirrors that entry's real probe verdict —
        // green 可读·可写 when proven, never faked.
        let probe = location.id == "installed-apps"
            ? (model.probes["app-data-containers"] ?? .notProbed)
            : (model.probes[location.id] ?? .notProbed)
        switch probe {
        case .notProbed where location.id != "installed-apps"
            && FileLocationsModel.onDemandProbeIDs.contains(location.id):
            badge("files.locations.probe.tap_to_scan", tone: .neutral)
        case .notProbed where model.isProbing:
            // Queued behind the banner round: probing, not idle.
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("files.locations.probe.probing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
        case .available(let routeName, let writeState, let entryCount):
            HStack(spacing: 6) {
                badge(
                    writeState.labelKey,
                    tone: writeState.showsWritableBadge
                        ? .positive : .neutral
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
                // Yuhao 0.3.10: partial = granted, green like writable.
                badge("files.locations.probe.partial", tone: .positive)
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
            router.push(.fileDirectory(relativePath: ""), in: .home)
        case .installedApps:
            // Yuhao 0.3.10: skip the empty LS list page;
            // go straight to app data containers. The
            // InstalledAppsView code stays for later.
            router.push(
                .privilegedDirectory(
                    access: .privateDirectory(
                        rootPath:
                            "/private/var/mobile/Containers/Data/Application"),
                    path:
                        "/private/var/mobile/Containers/Data/Application",
                    allowsAssumedWritable: true),
                in: .home)
        case .privateDirectory, .passes, .appGroup, .systemGroup:
            router.push(
                .privilegedDirectory(
                    access: location.access, path: location.openPath,
                    allowsAssumedWritable:
                        location.allowsAssumedWritable),
                in: .home
            )
        }
    }
}
