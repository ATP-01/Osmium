import Foundation
import Observation
import SwiftUI

/// One installed app whose bundle container path came from the
/// LaunchServices CSStore itself — never guessed from a data
/// container, whose UUID says nothing about the bundle UUID.
struct InstalledApp: Identifiable, Hashable, Sendable {
    let bundleID: String
    let displayName: String
    /// Absolute `.app` path from the CSStore record.
    let bundlePath: String

    var id: String { bundleID }
}

/// WQFiles-style installed-apps list: read the LaunchServices
/// CSStore through an authorized grant, parse it with the existing
/// parser, list apps by name. The store's home moved across iOS
/// versions, so discovery tries the known containers in order and
/// stops at the first store that parses; every attempt is one
/// serialized acquisition, and failure is reported honestly
/// instead of showing a fabricated list.
@MainActor
@Observable
final class InstalledAppsModel {
    /// Candidate-stage progress (0.3.9). Candidates are
    /// hit-or-short-circuit with wildly uneven costs, so the
    /// stage is text, not a 1/3 bar; only the InternalDaemon
    /// container walk has a real total.
    struct Progress: Equatable, Sendable {
        var stageKey: String
        var candidateIndex: Int
        var candidateCount: Int
        var scannedContainers: Int?
        var totalContainers: Int?
    }

    private(set) var apps: [InstalledApp] = []
    private(set) var isLoading = false
    private(set) var progress: Progress?
    private(set) var errorMessage: String?
    /// Localized failure headline/explanation + folded raw
    /// detail for every candidate that was tried.
    private(set) var failurePresentation:
        SystemAccessErrorPresentation?
    private(set) var failureDetails: [String] = []
    private var loaded = false
    /// The InternalDaemon walk hit its deadline before every
    /// listed container was checked: lsd may sit in the
    /// unscanned remainder, so a nil result from that
    /// candidate is a transient incomplete, never proof the
    /// store is absent (gate stage 8).
    private var internalDaemonWalkIncomplete = false
    /// Process-wide scan cache: re-entering the page must not
    /// re-walk containers and re-parse the store every time.
    private static var cachedApps: [InstalledApp] = []
    private static var cachedAt: Date?
    private static var cachedRoute: AccessRoute?
    private static var failedAt: Date?
    private static var failedRoute: AccessRoute?
    /// The failure verdict itself, replayed verbatim inside
    /// the 60 s window: recomputing from no failures rewrote
    /// a transient timeout as a hard refusal and dropped
    /// the technical detail (agy 0.3.9 P2).
    private static var cachedFailurePresentation:
        SystemAccessErrorPresentation?
    private static var cachedFailureDetails: [String] = []

    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared
    ) {
        self.access = access
        self.routes = routes
    }

    func load(force: Bool = false) async {
        guard !isLoading, force || !loaded else { return }
        // Route switch invalidates every static cache: verdicts from
        // the old route must not pose as current-route results.
        if Self.cachedRoute != nil, Self.cachedRoute != routes.route {
            Self.cachedApps = []; Self.cachedAt = nil; Self.cachedRoute = nil
        }
        if Self.failedRoute != nil, Self.failedRoute != routes.route {
            Self.failedAt = nil; Self.failedRoute = nil
            Self.cachedFailurePresentation = nil
            Self.cachedFailureDetails = []
        }
        if !force, let cachedAt = Self.cachedAt,
           Self.cachedRoute == routes.route,
           Date().timeIntervalSince(cachedAt) < 300,
           !Self.cachedApps.isEmpty {
            apps = Self.cachedApps
            loaded = true
            return
        }
        if !force, let failedAt = Self.failedAt,
           Self.failedRoute == routes.route,
           Date().timeIntervalSince(failedAt) < 60 {
            apps = []
            loaded = true
            failurePresentation = Self.cachedFailurePresentation
                ?? Self.failurePresentation(failures: [])
            failureDetails = Self.cachedFailureDetails
            errorMessage = failurePresentation?.headline
            return
        }
        let scanRoute = routes.route
        internalDaemonWalkIncomplete = false
        isLoading = true
        errorMessage = nil
        failurePresentation = nil
        failureDetails = []
        defer {
            isLoading = false
            progress = nil
        }
        var failures: [any Error] = []
        for (index, candidate) in Self.candidates.enumerated() {
            progress = Progress(
                stageKey: candidate.stageKey,
                candidateIndex: index + 1,
                candidateCount: Self.candidates.count,
                scannedContainers: nil, totalContainers: nil)
            do {
                if let snapshot = try await scan(candidate, route: scanRoute) {
                    let found = Self.apps(from: snapshot)
                    // A store that parses but yields no verified
                    // bundle paths is not proof the next candidate
                    // is empty too.
                    guard !found.isEmpty else { continue }
                    apps = found
                    loaded = true
                    Self.cachedApps = found
                    Self.cachedAt = Date()
                    Self.cachedRoute = scanRoute
                    Self.failedAt = nil
                    Self.failedRoute = nil
                    Self.cachedFailurePresentation = nil
                    Self.cachedFailureDetails = []
                    return
                }
                if internalDaemonWalkIncomplete {
                    // Recorded, not thrown: the remaining
                    // candidates may still hold the store,
                    // but if none does, the verdict is
                    // retry-later, not empty/refused over a
                    // walk that never finished.
                    internalDaemonWalkIncomplete = false
                    // timedOut, not a -6 acquisition code:
                    // -6 means hard refusal on worse_query,
                    // and this walk is route-agnostic.
                    failures.append(SystemAccessError.timedOut)
                }
            } catch is CancellationError {
                return
            } catch {
                failures.append(error)
                // Transient daemon load: stop instead of piling
                // the remaining candidates onto a loaded daemon.
                if PrivilegedAccessModel.isTransient(error) { break }
            }
        }
        // Keep a previously loaded list on refresh failure, but do
        // not poison the failure cache while a usable list is on
        // screen: the next entry must retry, not replay the failure
        // over the kept list.
        if apps.isEmpty, Self.cachedRoute == routes.route {
            apps = Self.cachedApps
        }
        if apps.isEmpty {
            Self.failedAt = Date()
            Self.failedRoute = scanRoute
        } else {
            Self.failedAt = nil
            Self.failedRoute = nil
        }
        loaded = true
        failurePresentation = Self.failurePresentation(
            failures: failures,
            candidateCount: Self.candidates.count)
        failureDetails = failures.map(\.localizedDescription)
        if apps.isEmpty {
            Self.cachedFailurePresentation = failurePresentation
            Self.cachedFailureDetails = failureDetails
        } else {
            Self.cachedFailurePresentation = nil
            Self.cachedFailureDetails = []
        }
        errorMessage = failurePresentation?.headline
    }

    /// Honest degradation: every candidate hard-refused is a
    /// channel-scope verdict with the App Data alternative;
    /// a transient daemon failure is retry-later. Neither
    /// mentions Bundle ID — App Data working on the same
    /// device already proves the signing is fine.
    nonisolated static func failurePresentation(
        failures: [any Error], candidateCount: Int = 3
    ) -> SystemAccessErrorPresentation {
        let presentations = failures.map {
            SystemAccessErrorPresentation.present($0)
        }
        // The denied copy says every system location was
        // tried and refused: that verdict needs a hard
        // refusal from each candidate. One refusal plus
        // candidates that simply held no store is the
        // neutral case below (gate stage 2).
        let allHard = presentations.count == candidateCount
            && presentations.allSatisfy(\.isHardRefusal)
        let anyTransient = presentations.contains(
            where: \.isTransient)
        if allHard {
            return SystemAccessErrorPresentation(
                headline: NSLocalizedString(
                    "files.installed_apps.denied.title", comment: ""),
                explanation: NSLocalizedString(
                    "files.installed_apps.denied.detail", comment: ""),
                technicalDetail: failures
                    .map(\.localizedDescription)
                    .joined(separator: "\n"),
                category: .outOfScope, code: nil)
        }
        if anyTransient {
            return SystemAccessErrorPresentation(
                headline: NSLocalizedString(
                    "files.installed_apps.transient.title", comment: ""),
                explanation: NSLocalizedString(
                    "files.error.retry_later", comment: ""),
                technicalDetail: failures
                    .map(\.localizedDescription)
                    .joined(separator: "\n"),
                category: .transientDaemon, code: nil)
        }
        // Neither all-hard nor transient (or no failure was
        // recorded at all): neutral wording. Claiming the
        // system refused all 3 locations here invented a
        // verdict the attempts never produced.
        return SystemAccessErrorPresentation(
            headline: NSLocalizedString(
                "files.installed_apps.empty", comment: ""),
            explanation: NSLocalizedString(
                "files.installed_apps.unknown.detail", comment: ""),
            technicalDetail: failures
                .map(\.localizedDescription)
                .joined(separator: "\n"),
            category: .filesystem, code: nil)
    }

    /// Pure mapping from a parsed store to the list, split out so
    /// tests can pin it: only records with a verified bundle path
    /// under the Bundle root are listed.
    nonisolated static func apps(from snapshot: LaunchServicesSnapshot) -> [InstalledApp] {
        snapshot.bundlePaths.compactMap { bundleID, path in
            let clean = path.hasSuffix("/") ? String(path.dropLast()) : path
            let prefix = "/private/var/containers/Bundle/Application/"
            guard clean.hasPrefix(prefix), clean.hasSuffix(".app")
            else { return nil }
            // Exactly <UUID>/<Name>.app, no traversal or nesting.
            let rest = clean.dropFirst(prefix.count)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard rest.count == 2,
                  UUID(uuidString: String(rest[0])) != nil,
                  !rest[1].hasPrefix(".")
            else { return nil }
            let name = LaunchServicesStoreParser.resolveDisplayName(
                bundleID: bundleID, snapshot: snapshot) ?? bundleID
            return InstalledApp(
                bundleID: bundleID, displayName: name, bundlePath: clean)
        }
        .sorted {
            let order = $0.displayName
                .localizedStandardCompare($1.displayName)
            return order == .orderedSame
                ? $0.bundleID < $1.bundleID
                : order == .orderedAscending
        }
    }

    private enum Candidate {
        /// iOS 16+: lsd's InternalDaemon container holds the store
        /// under Library/Caches; the root lists like App Data does.
        case internalDaemonRoot
        /// Older layout: store directly in mobile Library/Caches.
        case mobileLibraryCaches
        /// Named System Group container for lsd, when present.
        case lsdSystemGroup

        var stageKey: String {
            switch self {
            case .internalDaemonRoot:
                return "files.installed_apps.stage.internal_daemon"
            case .mobileLibraryCaches:
                return "files.installed_apps.stage.mobile_caches"
            case .lsdSystemGroup:
                return "files.installed_apps.stage.lsd_group"
            }
        }
    }

    private static let candidates: [Candidate] = [
        .internalDaemonRoot, .mobileLibraryCaches, .lsdSystemGroup
    ]

    /// Every listed InternalDaemon directory is walk work.
    /// No truncation cap: capping at 256 and reporting the
    /// capped count as the progress total showed a fake
    /// 256/256 full bar and could cut lsd's container out
    /// of the walk entirely (gate stage 7). The 30 s
    /// deadline bounds the walk; the total stays the real
    /// listed count, and an unfinished walk is recorded
    /// as incomplete instead of reading as scanned.
    nonisolated static func internalDaemonContainers(
        from entries: [AccessEntry]
    ) -> [AccessEntry] {
        entries.filter(\.isDirectory)
    }

    private func scan(_ candidate: Candidate, route: AccessRoute) async throws
        -> LaunchServicesSnapshot?
    {
        switch candidate {
        case .internalDaemonRoot:
            let root = "/private/var/mobile/Containers/Data/InternalDaemon"
            let lease = try await acquire(.privateDirectory(root), route: route)
            // Identify lsd's container by its metadata plist
            // first: walking Library/Caches in every daemon
            // container would fall through to a daemon acquire
            // per missing directory.
            do {
                let entries = Self.internalDaemonContainers(
                    from: try await lease.list())
                let deadline = Date().addingTimeInterval(30)
                for (entryIndex, entry) in entries.enumerated() {
                    // Real total now known: determinate walk.
                    progress = Progress(
                        stageKey:
                            "files.installed_apps.stage.containers",
                        candidateIndex: 1,
                        candidateCount: Self.candidates.count,
                        scannedContainers: entryIndex,
                        totalContainers: entries.count)
                    try Task.checkCancellation()
                    guard Date() < deadline else {
                        internalDaemonWalkIncomplete = true
                        break
                    }
                    // Count this container once its check is
                    // decided, so a full walk reaches
                    // total/total instead of stalling at
                    // total-1 (gate stage 2). Registered
                    // after the deadline/cancel guards: an
                    // unstarted container is not scanned.
                    defer {
                        progress = Progress(
                            stageKey:
                                "files.installed_apps.stage.containers",
                            candidateIndex: 1,
                            candidateCount:
                                Self.candidates.count,
                            scannedContainers: entryIndex + 1,
                            totalContainers: entries.count)
                    }
                    guard try await isLaunchServicesContainer(
                        entry.file.relativePath, lease: lease)
                    else { continue }
                    if let snapshot = try await store(
                        in: [entry.file.relativePath, "Library", "Caches"],
                        lease: lease) {
                        await lease.close()
                        return snapshot
                    }
                }
            } catch {
                await lease.close()
                throw error
            }
            await lease.close()
            return nil
        case .mobileLibraryCaches:
            let lease = try await acquire(
                .privateDirectory("/private/var/mobile/Library/Caches"),
                route: route)
            do {
                let snapshot = try await store(in: [], lease: lease)
                await lease.close()
                return snapshot
            } catch {
                await lease.close()
                throw error
            }
        case .lsdSystemGroup:
            let lease = try await acquire(
                .systemGroup("systemgroup.com.apple.lsd"),
                directory: ["Library", "Caches"], route: route)
            do {
                let snapshot = try await store(
                    in: [], lease: lease)
                await lease.close()
                return snapshot
            } catch {
                await lease.close()
                throw error
            }
        }
    }

    /// Metadata check under the held ancestor lease: a child lease
    /// walks descriptors inside the one grant, so scanning every
    /// listed container costs zero extra daemon acquisitions (a
    /// per-container acquire evicted the ancestor cache and could
    /// issue one daemon request per container).
    private func isLaunchServicesContainer(
        _ name: String, lease: any AccessLease
    ) async throws -> Bool {
        let child: any AccessLease
        do {
            child = try await lease.childLease(directory: [name])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if PrivilegedAccessModel.isTransient(error) { throw error }
            return false
        }
        let entries: [AccessEntry]
        do {
            entries = try await child.list()
        } catch {
            await child.close()
            if error is CancellationError
                || PrivilegedAccessModel.isTransient(error) {
                throw error
            }
            return false
        }
        guard let metadata = entries.first(where: {
                $0.file.relativePath
                    == ".com.apple.mobile_container_manager.metadata.plist"
              }),
              metadata.file.bytes > 0,
              metadata.file.bytes <= 1_048_576
        else {
            await child.close()
            return false
        }
        let data: Data?
        do {
            data = try await child.read(
                ".com.apple.mobile_container_manager.metadata.plist")
        } catch {
            await child.close()
            if error is CancellationError
                || PrivilegedAccessModel.isTransient(error) {
                throw error
            }
            return false
        }
        await child.close()
        guard let data,
              let plist = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any]
        else { return false }
        return plist["MCMMetadataIdentifier"] as? String == "com.apple.lsd"
    }

    /// Lists one Caches directory under a held lease and parses the
    /// newest-looking CSStore in it. Listing a subdirectory goes
    /// through a fresh lease on that exact directory so relative
    /// reads stay inside one grant.
    private func store(in subdirectory: [String], lease: any AccessLease)
        async throws -> LaunchServicesSnapshot?
    {
        // Child lease under the held grant: no daemon acquisition
        // for a subdirectory the ancestor already covers.
        let dirLease: any AccessLease
        let ownsDirLease: Bool
        if subdirectory.isEmpty {
            dirLease = lease
            ownsDirLease = false
        } else {
            dirLease = try await lease.childLease(directory: subdirectory)
            ownsDirLease = true
        }
        do {
            let stores = try await dirLease.list()
                .filter {
                    !$0.isDirectory
                        && $0.file.relativePath.hasPrefix(
                            "com.apple.LaunchServices-")
                        && $0.file.relativePath.hasSuffix(".csstore")
                        // Parser bound, checked before the
                        // unbounded lease read.
                        && $0.file.bytes >= Int64(
                            LaunchServicesStoreParser.minStoreBytes)
                        && $0.file.bytes <= Int64(
                            LaunchServicesStoreParser.maxStoreBytes)
                }
                .sorted { $0.file.modifiedAt > $1.file.modifiedAt }
                .prefix(4)
            for store in stores {
                try Task.checkCancellation()
                let data: Data
                do {
                    data = try await dirLease.read(
                        store.file.relativePath)
                } catch {
                    if error is CancellationError
                        || PrivilegedAccessModel.isTransient(error) {
                        throw error
                    }
                    continue
                }
                guard data.count
                        <= LaunchServicesStoreParser.maxStoreBytes
                else { continue }
                // Whole-file scan off the main actor.
                let snapshot = await Task.detached(priority: .utility) {
                    LaunchServicesStoreParser.parseStore(data: data)
                }.value
                if let snapshot,
                   !Self.apps(from: snapshot).isEmpty {
                    if ownsDirLease { await dirLease.close() }
                    return snapshot
                }
            }
        } catch {
            if ownsDirLease { await dirLease.close() }
            throw error
        }
        if ownsDirLease { await dirLease.close() }
        return nil
    }

    private func acquire(
        _ target: AccessTarget, directory: [String] = [],
        route: AccessRoute
    ) async throws -> any AccessLease {
        try await access.acquire(
            target,
            directory: directory,
            actions: [.list, .read],
            route: route,
            timeout: .seconds(12),
            lifetime: .seconds(120)
        )
    }
}

public struct InstalledAppsView: View {
    private let router: AppRouter
    @State private var model = InstalledAppsModel()
    @State private var searchText = ""

    public init(router: AppRouter) {
        self.router = router
    }

    private var loadingText: String {
        guard let progress = model.progress else {
            return NSLocalizedString(
                "files.installed_apps.scanning", comment: "")
        }
        return String(
            format: NSLocalizedString(
                "files.installed_apps.stage_format", comment: ""),
            Int64(progress.candidateIndex),
            Int64(progress.candidateCount),
            NSLocalizedString(progress.stageKey, comment: ""))
    }

    private var visibleApps: [InstalledApp] {
        guard !searchText.isEmpty else { return model.apps }
        return model.apps.filter {
            $0.displayName.localizedCaseInsensitiveContains(searchText)
                || $0.bundleID.localizedCaseInsensitiveContains(searchText)
        }
    }

    public var body: some View {
        Group {
            if model.isLoading && model.apps.isEmpty {
                VStack(spacing: 10) {
                    if let progress = model.progress,
                       let scanned = progress.scannedContainers,
                       let total = progress.totalContainers,
                       total > 0 {
                        ProgressView(
                            value: Double(scanned),
                            total: Double(total))
                            .frame(maxWidth: 260)
                        Text("\(scanned) / \(total)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                    Text(loadingText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.apps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox")
                        .font(.title)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if let presentation = model.failurePresentation {
                        Text(presentation.headline)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(presentation.explanation)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if !model.failureDetails.isEmpty {
                            DisclosureGroup(
                                "files.error.technical_detail") {
                                VStack(
                                    alignment: .leading, spacing: 4) {
                                    ForEach(
                                        model.failureDetails,
                                        id: \.self) { detail in
                                        Text(detail)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                            .font(.footnote)
                        }
                    } else {
                        Text(model.errorMessage
                            ?? NSLocalizedString(
                                "files.installed_apps.empty",
                                comment: ""))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button("files.locations.reprobe") {
                        Task { await model.load(force: true) }
                    }
                    .buttonStyle(.bordered)
                    // The container list the user most likely
                    // wanted is reachable even when the
                    // LaunchServices store is not.
                    Button("files.installed_apps.open_app_data") {
                        router.push(
                            .privilegedDirectory(
                                access: .privateDirectory(
                                    rootPath:
                                        "/private/var/mobile/Containers/Data/Application"),
                                path:
                                    "/private/var/mobile/Containers/Data/Application",
                                allowsAssumedWritable: true),
                            in: .home)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier(
                        "files.installedApps.openAppData")
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if let errorMessage = model.errorMessage {
                        Label(
                            errorMessage,
                            systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if visibleApps.isEmpty {
                        Text("files.installed_apps.no_matches")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                    List(visibleApps) { app in
                    Button {
                        router.push(
                            .privilegedDirectory(
                                access: .privateDirectory(
                                    rootPath: app.bundlePath),
                                path: app.bundlePath,
                                // Signed app bundles sit outside
                                // the green-badge policy and are
                                // almost certainly write-denied:
                                // grey unverified until a real
                                // write earns verified. Sub-
                                // directories inherit this flag
                                // (PrivilegedDirectoryView.open).
                                allowsAssumedWritable: false),
                            in: .home)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.displayName)
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text(app.bundleID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier(
                        "files.installedApp.\(app.bundleID)")
                    }
                    }
                }
                .searchable(text: $searchText)
            }
        }
        .navigationTitle("files.locations.installed_apps")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.load(force: true) }
                } label: {
                    if model.isLoading {
                        ProgressView()
                    } else {
                        Text("common.refresh")
                    }
                }
                .disabled(model.isLoading)
                .accessibilityIdentifier("files.installedApps.refresh")
            }
        }
        .task { await model.load() }
    }
}
