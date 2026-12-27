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
        // Route switch invalidates every static cache: verdicts from
        // the old route must not pose as current-route results.
        if Self.cachedRoute != nil, Self.cachedRoute != routes.route {
            Self.cachedApps = []; Self.cachedAt = nil; Self.cachedRoute = nil
        }
        if Self.failedRoute != nil, Self.failedRoute != routes.route {
            Self.failedAt = nil; Self.failedRoute = nil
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
            errorMessage = String(
                format: NSLocalizedString(
                    "files.installed_apps.unavailable_format", comment: ""),
                NSLocalizedString(
                    "files.installed_apps.empty", comment: ""))
            return
        }
        let scanRoute = routes.route
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        var failures: [String] = []
        for candidate in Self.candidates {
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
                let entries = try await lease.list()
                    .filter(\.isDirectory).prefix(256)
                let deadline = Date().addingTimeInterval(30)
                for entry in entries {
                    try Task.checkCancellation()
                    guard Date() < deadline else { break }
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
    /// walks descriptors inside the one grant, so scanning up to
    /// 256 containers costs zero extra daemon acquisitions (a
    /// per-container acquire evicted the ancestor cache and could
    /// issue 256 daemon requests).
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
