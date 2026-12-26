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
    private(set) var apps: [InstalledApp] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private var loaded = false
    /// Process-wide scan cache: re-entering the page must not
    /// re-walk containers and re-parse the store every time.
    private static var cachedApps: [InstalledApp] = []
    private static var cachedAt: Date?
    private static var cachedRoute: AccessRoute?
    private static var failedAt: Date?
    private static var failedRoute: AccessRoute?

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
            apps = Self.cachedRoute == routes.route
                ? Self.cachedApps : []
            loaded = true
            errorMessage = NSLocalizedString(
                "files.installed_apps.empty", comment: "")
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        var failures: [String] = []
        for candidate in Self.candidates {
            do {
                if let snapshot = try await scan(candidate) {
                    let found = Self.apps(from: snapshot)
                    // A store that parses but yields no verified
                    // bundle paths is not proof the next candidate
                    // is empty too.
                    guard !found.isEmpty else { continue }
                    apps = found
                    loaded = true
                    Self.cachedApps = found
                    Self.cachedAt = Date()
                    Self.cachedRoute = routes.route
                    Self.failedAt = nil
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                failures.append(error.localizedDescription)
                // Transient daemon load: stop instead of piling
                // the remaining candidates onto a loaded daemon.
                if PrivilegedAccessModel.isTransient(error) { break }
            }
        }
        // Keep a previously loaded list on refresh failure.
        if apps.isEmpty, Self.cachedRoute == routes.route {
            apps = Self.cachedApps
        }
        Self.failedAt = Date()
        Self.failedRoute = routes.route
        loaded = true
        errorMessage = String(
            format: NSLocalizedString(
                "files.installed_apps.unavailable_format", comment: ""),
            failures.first ?? NSLocalizedString(
                "files.installed_apps.empty", comment: ""))
    }

    /// Pure mapping from a parsed store to the list, split out so
    /// tests can pin it: only records with a verified bundle path
    /// under the Bundle root are listed.
    static func apps(from snapshot: LaunchServicesSnapshot) -> [InstalledApp] {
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
    }

    private static let candidates: [Candidate] = [
        .internalDaemonRoot, .mobileLibraryCaches, .lsdSystemGroup
    ]

    private func scan(_ candidate: Candidate) async throws
        -> LaunchServicesSnapshot?
    {
        switch candidate {
        case .internalDaemonRoot:
            let root = "/private/var/mobile/Containers/Data/InternalDaemon"
            let lease = try await acquire(.privateDirectory(root))
            // Identify lsd's container by its metadata plist
            // first: walking Library/Caches in every daemon
            // container would fall through to a daemon acquire
            // per missing directory.
            do {
                let entries = try await lease.list()
                    .filter(\.isDirectory).prefix(256)
                let deadline = Date().addingTimeInterval(30)
                for entry in entries {
                    try Task.checkCancellation()
                    guard Date() < deadline else { break }
                    let container = root + "/" + entry.file.relativePath
                    guard try await isLaunchServicesContainer(container)
                    else { continue }
                    if let snapshot = try await store(
                        in: entry.file.relativePath + "/Library/Caches",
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
                .privateDirectory("/private/var/mobile/Library/Caches"))
            do {
                let snapshot = try await store(in: nil, lease: lease)
                await lease.close()
                return snapshot
            } catch {
                await lease.close()
                throw error
            }
        case .lsdSystemGroup:
            let lease = try await acquire(
                .systemGroup("systemgroup.com.apple.lsd"))
            do {
                let snapshot = try await store(
                    in: "Library/Caches", lease: lease)
                await lease.close()
                return snapshot
            } catch {
                await lease.close()
                throw error
            }
        }
    }

    private func isLaunchServicesContainer(_ path: String) async throws
        -> Bool
    {
        let lease: any AccessLease
        do {
            lease = try await acquire(.privateDirectory(path))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if PrivilegedAccessModel.isTransient(error) { throw error }
            return false
        }
        // Size-check before the unbounded lease read.
        let entries: [AccessEntry]
        do {
            entries = try await lease.list()
        } catch {
            await lease.close()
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
            await lease.close()
            return false
        }
        let data: Data?
        do {
            data = try await lease.read(
                ".com.apple.mobile_container_manager.metadata.plist")
        } catch {
            await lease.close()
            if error is CancellationError
                || PrivilegedAccessModel.isTransient(error) {
                throw error
            }
            return false
        }
        await lease.close()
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
    private func store(in subdirectory: String?, lease: any AccessLease)
        async throws -> LaunchServicesSnapshot?
    {
        let dirLease: any AccessLease
        if let subdirectory {
            dirLease = try await acquire(
                .privateDirectory(
                    lease.workspaceRootURL.path + "/" + subdirectory))
        } else {
            dirLease = lease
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
                    if subdirectory != nil { await dirLease.close() }
                    return snapshot
                }
            }
        } catch {
            if subdirectory != nil { await dirLease.close() }
            throw error
        }
        if subdirectory != nil { await dirLease.close() }
        return nil
    }

    private func acquire(_ target: AccessTarget) async throws
        -> any AccessLease
    {
        try await access.acquire(
            target,
            directory: [],
            actions: [.list, .read],
            route: routes.route,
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
                    ProgressView()
                    Text("files.installed_apps.scanning")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.apps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox")
                        .font(.title)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(model.errorMessage
                        ?? NSLocalizedString(
                            "files.installed_apps.empty", comment: ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("files.locations.reprobe") {
                        Task { await model.load(force: true) }
                    }
                    .buttonStyle(.bordered)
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
                    }
                    List(visibleApps) { app in
                    Button {
                        router.push(
                            .privilegedDirectory(
                                access: .privateDirectory(
                                    rootPath: app.bundlePath),
                                path: app.bundlePath),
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
