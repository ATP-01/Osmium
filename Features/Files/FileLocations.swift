import Darwin
import Foundation
import Observation

/// How a file location is reached. Privileged locations reuse the existing
/// `SystemAccess` engine; nothing here invents a parallel bypass.
public enum FileLocationAccess: Hashable, Sendable {
    /// Osmium's own Documents sandbox, served by `DocumentFileService`.
    case documents
    /// A system directory reached through a consumed sandbox extension.
    case privateDirectory(rootPath: String)
    /// Wallet pass cards, reached through the engine's dedicated target.
    case passes(rootPath: String)
    /// An App Group container the sandbox itself serves.
    case appGroup(identifier: String, rootPath: String)
    /// One named System Group container, granted individually by
    /// identifier (the SystemGroup root itself is never granted).
    case systemGroup(identifier: String, rootPath: String)
    /// Installed-apps list (LaunchServices CSStore scan); tapping an
    /// app opens its own bundle container, granted individually.
    case installedApps(rootPath: String)

    public var rootPath: String? {
        switch self {
        case .documents:
            return nil
        case .privateDirectory(let rootPath), .passes(let rootPath),
             .appGroup(_, let rootPath), .systemGroup(_, let rootPath),
             .installedApps(let rootPath):
            return rootPath
        }
    }

    public var isPrivileged: Bool {
        if case .documents = self { return false }
        return true
    }
}

/// One entry on the Files tab root: a place the user can actually open,
/// with the absolute path shown up front instead of hidden behind a
/// sandbox-only browser.
struct FileLocation: Identifiable, Hashable, Sendable {
    let id: String
    let titleKey: String
    let systemImage: String
    /// Absolute path displayed on the row. For Documents this is the real
    /// sandbox path; for an unresolved App Group it is the group identifier.
    let displayPath: String
    /// Directory actually opened/probed when the container root
    /// itself is not listable (MobileGestalt root listing is
    /// refused on device; Library/Caches is the usable subtree).
    let openPath: String
    let access: FileLocationAccess

    init(
        id: String,
        titleKey: String,
        systemImage: String,
        displayPath: String,
        openPath: String? = nil,
        access: FileLocationAccess
    ) {
        self.id = id
        self.titleKey = titleKey
        self.systemImage = systemImage
        self.displayPath = displayPath
        self.openPath = openPath ?? displayPath
        self.access = access
    }
}

/// The location catalog. Every privileged path listed here is one the
/// existing engines already open: Appearance and System Tweaks use
/// SpringBoard/Preferences under `/private/var/mobile/Library`, Wallet uses
/// Passes/Cards, and the app-container roots are the ones the app directory
/// and cache engines resolve. Listing a root here only means the engine will
/// be asked for it; the probe result decides what the row claims.
enum FileLocationCatalog {
    static func locations(
        documentsRootURL: URL,
        appGroupIdentifier: String,
        appGroupContainerURL: URL?
    ) -> [FileLocation] {
        var result: [FileLocation] = [
            FileLocation(
                id: "documents",
                titleKey: "files.locations.documents",
                systemImage: "folder.fill",
                displayPath: documentsRootURL.path,
                access: .documents
            ),
            privileged(
                id: "mobile-library",
                titleKey: "files.locations.mobile_library",
                systemImage: "lock.open.fill",
                path: "/private/var/mobile/Library"
            ),
            privileged(
                id: "springboard",
                titleKey: "files.locations.springboard",
                systemImage: "iphone",
                path: "/private/var/mobile/Library/SpringBoard"
            ),
            privileged(
                id: "preferences",
                titleKey: "files.locations.preferences",
                systemImage: "slider.horizontal.3",
                path: "/private/var/mobile/Library/Preferences"
            ),
            privileged(
                id: "app-data-containers",
                titleKey: "files.locations.app_data_containers",
                systemImage: "app.badge.fill",
                path: "/private/var/mobile/Containers/Data/Application"
            ),
            privileged(
                id: "app-group-containers",
                titleKey: "files.locations.app_group_containers",
                systemImage: "square.stack.3d.up.fill",
                path: "/private/var/mobile/Containers/Shared/AppGroup"
            ),
            // The SystemGroup and Bundle roots are structurally
            // refused as a whole; list the narrower containers the
            // exploit actually grants instead of dead cards.
            FileLocation(
                id: "mobilegestalt-container",
                titleKey: "files.locations.mobilegestalt_container",
                systemImage: "gearshape.2.fill",
                displayPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache",
                openPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches",
                access: .systemGroup(
                    identifier: "systemgroup.com.apple.mobilegestaltcache",
                    rootPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache"
                )
            ),
            FileLocation(
                id: "configuration-profiles-container",
                titleKey: "files.locations.configuration_profiles_container",
                systemImage: "doc.badge.gearshape.fill",
                displayPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles",
                openPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library",
                access: .systemGroup(
                    identifier: "systemgroup.com.apple.configurationprofiles",
                    rootPath: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles"
                )
            ),
            FileLocation(
                id: "installed-apps",
                titleKey: "files.locations.installed_apps",
                systemImage: "shippingbox.fill",
                displayPath: "/private/var/containers/Bundle/Application",
                access: .installedApps(
                    rootPath: "/private/var/containers/Bundle/Application"
                )
            ),
            FileLocation(
                id: "passes-cards",
                titleKey: "files.locations.passes_cards",
                systemImage: "wallet.pass.fill",
                displayPath: "/private/var/mobile/Library/Passes/Cards",
                access: .passes(rootPath: "/private/var/mobile/Library/Passes/Cards")
            )
        ]

        if let appGroupContainerURL {
            result.append(
                FileLocation(
                    id: "own-app-group",
                    titleKey: "files.locations.own_app_group",
                    systemImage: "person.2.fill",
                    displayPath: appGroupContainerURL.path,
                    access: .appGroup(
                        identifier: appGroupIdentifier,
                        rootPath: appGroupContainerURL.path
                    )
                )
            )
        }
        return result
    }

    private static func privileged(
        id: String,
        titleKey: String,
        systemImage: String,
        path: String
    ) -> FileLocation {
        FileLocation(
            id: id,
            titleKey: titleKey,
            systemImage: systemImage,
            displayPath: path,
            access: .privateDirectory(rootPath: path)
        )
    }
}

/// Result of really asking the engine for a location. A location is only
/// called readable after a listing succeeded, and writable only after an
/// access check made while the lease was held; failures keep the engine's
/// own error text.
enum FileLocationProbe: Equatable, Sendable {
    case notProbed
    case probing
    case available(routeName: String?, writable: Bool, entryCount: Int)
    /// Root refused but known subdirectories work (Library root vs
    /// SpringBoard/Preferences on device): usable, not hard-denied.
    case partial(message: String)
    /// Transient daemon failure: no verdict, never cached as denial
    /// and never triggers the certificate-mismatch banner.
    case unverified(message: String)
    case unavailable(message: String)
}

/// Shared probe-result cache for the Home banner and Files Locations.
///
/// Device evidence 2026-12-26: every appearance re-probed every area,
/// and concurrent probes/pages hammered the daemon until verdicts
/// flip-flopped. One cache, five-minute TTL, manual re-probe forces a
/// refresh; navigation alone never re-probes.
final class PrivilegedProbeCache: @unchecked Sendable {
    static let shared = PrivilegedProbeCache()
    static let ttl: TimeInterval = 300
    /// Transient verdicts cache briefly: long enough to stop every
    /// appearance re-probing a loaded daemon, short enough to recover.
    static let transientTTL: TimeInterval = 60

    private let lock = NSLock()
    private var banner: (state: PrivilegedAccessModel.State, at: Date, ttl: TimeInterval)?
    private var locations: (probes: [String: FileLocationProbe], at: Date, ttl: TimeInterval)?
    private var generation = 0
    /// Shared single-flight: Home banner and Files models join the
    /// same in-flight probe instead of interleaving two rounds.
    private var bannerTask: (id: UUID, task: Task<Void, Never>)?
    private var locationsTask: (id: UUID, task: Task<Void, Never>)?
    /// Tail of the shared probe-turn chain. Since 0.3.3 the banner
    /// and locations live on the same Home screen; their rounds must
    /// run sequentially (second round hits the warm grant cache)
    /// instead of interleaving acquires against the daemon.
    /// Cleared by the tail task itself on completion, so a finished
    /// chain releases every round/model it retained while queued.
    private var probeTurnTail: (id: UUID, task: Task<Void, Never>)?

    var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }

    func bannerState(now: Date = Date()) -> PrivilegedAccessModel.State? {
        lock.lock(); defer { lock.unlock() }
        guard let banner, now.timeIntervalSince(banner.at) < banner.ttl else { return nil }
        return banner.state
    }

    func storeBanner(_ state: PrivilegedAccessModel.State, at date: Date = Date(),
                     generation expected: Int? = nil, ttl: TimeInterval = PrivilegedProbeCache.ttl) {
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != generation { return }
        banner = (state, date, ttl)
    }

    func locationProbes(now: Date = Date()) -> [String: FileLocationProbe]? {
        lock.lock(); defer { lock.unlock() }
        guard let locations, now.timeIntervalSince(locations.at) < locations.ttl else { return nil }
        return locations.probes
    }

    func storeLocations(_ probes: [String: FileLocationProbe], at date: Date = Date(),
                        generation expected: Int? = nil, ttl: TimeInterval = PrivilegedProbeCache.ttl) {
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != generation { return }
        locations = (probes, date, ttl)
    }

    func clearBannerTask(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if bannerTask?.id == id { bannerTask = nil }
    }
    func clearLocationsTask(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if locationsTask?.id == id { locationsTask = nil }
    }

    /// Atomic join-or-claim: returns the in-flight task to join, or
    /// installs `work`'s task as the single flight, queued behind
    /// the previous probe round (banner/locations serialization).
    /// Creating the
    /// task under the lock is safe (its @MainActor body is enqueued,
    /// never run synchronously here) and closes the force-after-join
    /// race where two joiners both fell through and started
    /// concurrent probe rounds.
    @MainActor
    func claimLocationsTask(
        _ work: @escaping @MainActor () async -> Void
    ) -> (task: Task<Void, Never>, id: UUID, claimed: Bool) {
        lock.lock(); defer { lock.unlock() }
        if let locationsTask { return (locationsTask.task, locationsTask.id, false) }
        let previous = probeTurnTail?.task
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            await work()
            // Self-clear: a claim whose claimer never clears must
            // not leak the cache/model chain (stage 9).
            self.clearLocationsTask(id: id)
            self.clearProbeTurn(id: id)
        }
        probeTurnTail = (id, task)
        locationsTask = (id, task)
        return (task, id, true)
    }
    @MainActor
    func claimBannerTask(
        _ work: @escaping @MainActor () async -> Void
    ) -> (task: Task<Void, Never>, id: UUID, claimed: Bool) {
        lock.lock(); defer { lock.unlock() }
        if let bannerTask { return (bannerTask.task, bannerTask.id, false) }
        let previous = probeTurnTail?.task
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            await work()
            self.clearBannerTask(id: id)
            self.clearProbeTurn(id: id)
        }
        probeTurnTail = (id, task)
        bannerTask = (id, task)
        return (task, id, true)
    }

    private func clearProbeTurn(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if probeTurnTail?.id == id { probeTurnTail = nil }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        banner = nil
        locations = nil
    }
}

@MainActor
@Observable
final class FileLocationsModel {
    let locations: [FileLocation]
    private(set) var probes: [String: FileLocationProbe] = [:]
    private(set) var isProbing = false
    /// Generation the in-flight round started under, and whether a
    /// re-entry arrived after a route switch cleared the cache
    /// mid-round. Without this, the old-route verdict latches on
    /// screen until manual re-probe.
    private var probeRoundGeneration: Int?
    private var pendingProbeRecheck = false

    private let documentsRootURL: URL
    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    /// Injectable for tests; production shares one cache app-wide.
    var probeCache = PrivilegedProbeCache()

    init(
        documentsRootURL: URL,
        appGroupIdentifier: String,
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared
    ) {
        self.documentsRootURL = documentsRootURL
        self.access = access
        self.routes = routes
        self.locations = FileLocationCatalog.locations(
            documentsRootURL: documentsRootURL,
            appGroupIdentifier: appGroupIdentifier,
            appGroupContainerURL: FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupIdentifier
            )
        )
    }

    /// True only after every privileged location was really probed and
    /// every one failed — the state a mismatched certificate install
    /// produces. Never true while a probe is still pending.
    var allPrivilegedUnavailable: Bool {
        // Never judge from stale verdicts while a round is queued.
        guard !isProbing else { return false }
        // The own App Group is sandbox-served, not privileged: counting it
        // would mask a certificate mismatch behind a container that always
        // opens.
        let privileged = locations.filter { location in
            if case .appGroup = location.access { return false }
            // Installed apps scan on open, never in the probe round.
            if case .installedApps = location.access { return false }
            // System Group extras are best-effort: a transient
            // MobileGestalt -44 (unverified) must not suppress the
            // certificate-mismatch banner for 300s.
            if case .systemGroup = location.access { return false }
            // Structural roots are always unavailable; counting them
            // would fake a certificate mismatch on transient failure.
            if Self.structurallyUnavailableIDs.contains(location.id) { return false }
            return location.access.isPrivileged
        }
        guard !privileged.isEmpty else { return false }
        // System Group success proves the certificate works, even
        // though its transient failure proves nothing (above).
        let systemGroupWorks = locations.contains { location in
            guard case .systemGroup = location.access else { return false }
            switch probes[location.id] ?? .notProbed {
            case .available, .partial: return true
            default: return false
            }
        }
        guard !systemGroupWorks else { return false }
        return privileged.allSatisfy { location in
            if case .unavailable = probes[location.id] ?? .notProbed { return true }
            return false
        }
    }

    /// Probes every location in turn. Sequential on purpose: acquisitions
    /// already serialize inside the engine, and one slow target must not
    /// starve the rows above it of their result.
    /// Roots the daemon structurally refuses as a whole (no scope for
    /// SystemGroup root, worse_query -6 for Bundle/Application root on
    /// device). Probing them every time only loads the daemon and
    /// poisons neighbouring verdicts; report honest unavailability
    /// once per probe round without an acquisition. Narrower known
    /// subtargets (MobileGestalt cache container, app containers via
    /// Data/Application) remain reachable through their own features.
    static let structurallyUnavailableIDs: Set<String> = []

    func probeAll(force: Bool = false) async {
        // Same-model re-entry (double-tap before the button
        // disables) must not queue a second full round; the
        // in-flight round already updates this model.
        guard !isProbing else {
            if probeCache.currentGeneration != probeRoundGeneration {
                pendingProbeRecheck = true
                // Old-route verdicts must not pose as current while
                // the recheck is queued behind the running round.
                for location in locations
                where !Self.structurallyUnavailableIDs.contains(location.id)
                    && location.id != "installed-apps" {
                    probes[location.id] = .probing
                }
            }
            return
        }
        // Join-or-claim loop: exactly one probe round runs at a time
        // across model instances. A force caller that joined someone
        // else's round loops and claims its own round afterwards
        // (sequential, never concurrent); a non-force caller takes
        // the joined round's cached verdict when one exists.
        while true {
            if !force, let cached = probeCache.locationProbes() {
                probes = cached
                return
            }
            let generation = probeCache.currentGeneration
            probeRoundGeneration = generation
            // Mark probing at claim/join time, not when the round
            // starts: queued behind a banner round (or joining
            // another model's round) must not present old-route
            // verdicts as current (stage 13).
            for location in locations
            where !Self.structurallyUnavailableIDs.contains(location.id)
                && location.id != "installed-apps" {
                probes[location.id] = .probing
            }
            let claim = probeCache.claimLocationsTask {
                await self.performProbeAll(generation: generation)
            }
            if claim.claimed {
                isProbing = true
                await claim.task.value
                probeCache.clearLocationsTask(id: claim.id)
                isProbing = false
                if pendingProbeRecheck,
                   probeCache.currentGeneration != generation {
                    pendingProbeRecheck = false
                    continue
                }
                pendingProbeRecheck = false
                return
            }
            // Joiners show probing too: their refresh button must
            // not stay enabled (a force tap would queue an extra
            // full round) while the joined round runs.
            isProbing = true
            await claim.task.value
            isProbing = false
            if pendingProbeRecheck,
               probeCache.currentGeneration != generation {
                pendingProbeRecheck = false
                continue
            }
            pendingProbeRecheck = false
            if !force {
                if let cached = probeCache.locationProbes() {
                    probes = cached
                    return
                }
                // Joined round left no cached verdict (transient or
                // generation-cleared): loop to claim a fresh round
                // instead of returning verdict-less.
            }
        }
    }

    private func performProbeAll(generation: Int) async {
        // No stale verdict presented as current during re-probe.
        for location in locations
        where !Self.structurallyUnavailableIDs.contains(location.id)
            && location.id != "installed-apps" {
            probes[location.id] = .probing
        }
        for location in locations {
            if Self.structurallyUnavailableIDs.contains(location.id) {
                probes[location.id] = .unavailable(
                    message: NSLocalizedString(
                        "files.locations.probe.root_unavailable", comment: "")
                )
                continue
            }
            // CSStore scan runs on open only; probing it every
            // round would hammer the daemon for a list nobody
            // asked to see yet.
            if location.id == "installed-apps" { continue }
            probes[location.id] = .probing
            probes[location.id] = await probe(location)
        }
        let fallbackFromUnverified = applyLibraryFallback()
        // Transient verdicts cache only briefly (never five minutes
        // as hard denials, never zero — that re-probed every
        // appearance and joiners claimed a second full round). A
        // Library partial derived from an unverified probe is still
        // transient evidence, so it must not pin the full TTL.
        // System Group probes are best-effort extras; their
        // transient failure must not shorten the whole round's
        // cache and re-probe everything every minute.
        let hasUnverified = fallbackFromUnverified
            || probes.contains { id, probe in
                guard id != "mobilegestalt-container",
                      id != "configuration-profiles-container"
                else { return false }
                if case .unverified = probe { return true }
                return false
            }
        probeCache.storeLocations(
            probes, generation: generation,
            ttl: hasUnverified ? PrivilegedProbeCache.transientTTL
                               : PrivilegedProbeCache.ttl)
    }

    /// Library root denied while SpringBoard/Preferences work is a
    /// partial grant, not a hard denial (device 2026-12-26).
    /// Returns true when the partial was derived from an unverified
    /// (transient) probe, so the caller caches it only briefly.
    @discardableResult
    private func applyLibraryFallback() -> Bool {
        let message: String
        let fromUnverified: Bool
        switch probes["mobile-library"] ?? .notProbed {
        case .unavailable(let text):
            message = text
            fromUnverified = false
        case .unverified(let text):
            message = text
            fromUnverified = true
        default: return false
        }
        let childWorks = ["springboard", "preferences", "passes-cards"].contains { id in
            switch probes[id] ?? .notProbed {
            case .available, .partial: return true
            default: return false
            }
        }
        guard childWorks else { return false }
        probes["mobile-library"] = .partial(message: message)
        return fromUnverified
    }

    func probe(_ location: FileLocation) async -> FileLocationProbe {
        switch location.access {
        case .documents:
            return probeDocuments()
        case .privateDirectory, .passes, .appGroup, .systemGroup:
            return await probePrivileged(location)
        case .installedApps:
            return .notProbed
        }
    }

    private func probeDocuments() -> FileLocationProbe {
        do {
            let entries = try FileManager.default.contentsOfDirectory(
                atPath: documentsRootURL.path
            )
            return .available(
                routeName: nil,
                writable: FileManager.default.isWritableFile(atPath: documentsRootURL.path),
                entryCount: entries.count
            )
        } catch {
            return .unavailable(message: error.localizedDescription)
        }
    }

    private func probePrivileged(_ location: FileLocation) async -> FileLocationProbe {
        do {
            let lease = try await PrivilegedDirectoryAccess.acquire(
                access: location.access,
                path: location.openPath,
                using: access,
                route: routes.route
            )
            do {
                let entries = try await lease.list()
                let writable = FileManager.default.isWritableFile(
                    atPath: lease.workspaceRootURL.path
                )
                let routeName = lease.route.displayName
                await lease.close()
                return .available(
                    routeName: routeName,
                    writable: writable,
                    entryCount: entries.count
                )
            } catch {
                await lease.close()
                // The grant itself succeeded; only listing failed
                // (device 2026-12-26: Library/MobileGestalt grants
                // landed r=1 w=1 while listing the root was refused).
                // That is partial availability, never a hard denial.
                // Cancellation/transient load stays unverified.
                // Only a permission refusal is structural evidence
                // the root is not listable; other list errors
                // (missing-entry races, expired lease, EMFILE...)
                // are no verdict and must not pin a 300s partial.
                guard PrivilegedAccessModel.isListPermissionRefusal(error)
                else {
                    return .unverified(message: error.localizedDescription)
                }
                return .partial(message: String(
                    format: NSLocalizedString(
                        "files.locations.probe.granted_not_listable_format",
                        comment: ""),
                    error.localizedDescription))
            }
        } catch {
            if error is CancellationError || PrivilegedAccessModel.isTransient(error) {
                return .unverified(message: error.localizedDescription)
            }
            return .unavailable(message: error.localizedDescription)
        }
    }
}

/// Shared lease acquisition for one absolute directory inside a location.
/// Subdirectories of a system location are granted at their ancestor root
/// and reached by relative components; subdirectories of the App Group
/// container stay on the App Group target with relative components, so a
/// sandbox-served container is never asked of a system route.
enum PrivilegedDirectoryAccess {
    static func acquire(
        access locationAccess: FileLocationAccess,
        path: String,
        using access: any SystemAccess,
        route: AccessRoute,
        allowTransientRetry: Bool = false
    ) async throws -> any AccessLease {
        let (target, directory, effectiveRoute) = try request(
            access: locationAccess,
            path: path,
            route: route
        )
        do {
            return try await access.acquire(
                target,
                directory: directory,
                actions: [.list, .read, .write, .replace],
                route: effectiveRoute,
                timeout: .seconds(12),
                lifetime: .seconds(15 * 60)
            )
        } catch {
            // Library ancestor refused but exact leaf may grant
            // (SpringBoard/Preferences on device): one leaf retry,
            // serialized + negative-cached by the engine.
            // Transient failure (timeout, daemon load codes -2/-6,
            // backend down) is not evidence the ancestor route is
            // wrong: a leaf retry would double daemon asks under
            // exactly the load the probe chain exists to avoid
            // (stage 15). Only a real refusal earns the leaf retry.
            if let accessError = error as? SystemAccessError {
                switch accessError {
                case .timedOut, .backendUnavailable, .expired, .closed:
                    throw error
                case .acquisitionFailed(_, let code, _)
                    where code == -2:
                    // Wallet leaf: daemon-not-answering (-2) is
                    // transient load (device 2026-12-27, worked
                    // before); one backed-off retry on a user tap
                    // only (probes never retry), past the 5s
                    // negative cache so it reaches the daemon.
                    guard allowTransientRetry,
                          case .passes = target else { throw error }
                    try await Task.sleep(for: .seconds(6))
                    return try await access.acquire(
                        target,
                        directory: directory,
                        actions: [.list, .read, .write, .replace],
                        route: effectiveRoute,
                        timeout: .seconds(12),
                        lifetime: .seconds(15 * 60)
                    )
                case .acquisitionFailed(_, let code, _)
                    where code == -6 || code == -44:
                    // Transient daemon-load codes: no leaf retry
                    // (double daemon ask under load, probes too).
                    throw error
                default:
                    break
                }
            }
            let libraryRoot = "/private/var/mobile/Library"
            guard case .privateDirectory(let targetPath) = target,
                  targetPath == libraryRoot, path != libraryRoot,
                  !path.hasPrefix(libraryRoot + "/Passes/Cards")
            else { throw error }
            return try await access.acquire(
                .privateDirectory(path),
                directory: [],
                actions: [.list, .read, .write, .replace],
                route: effectiveRoute,
                timeout: .seconds(12),
                lifetime: .seconds(15 * 60)
            )
        }
    }

    /// Pure mapping from a location + absolute path to the engine request,
    /// split out so tests can pin it without a device.
    static func request(
        access locationAccess: FileLocationAccess,
        path: String,
        route: AccessRoute
    ) throws -> (target: AccessTarget, directory: [String], route: AccessRoute) {
        // Normalize /var spelling FIRST: structural-root and Wallet
        // checks below compare against /private/var literals, so a
        // /var-spelled path bypassed them entirely.
        let path = path.hasPrefix("/var/") ? "/private" + path : path
        switch locationAccess {
        case .documents:
            throw SystemAccessError.invalidPath
        case .privateDirectory(let rawRoot):
            let rootPath = rawRoot.hasPrefix("/var/")
                ? "/private" + rawRoot : rawRoot
            try validate(path: path, inside: rootPath)
            // Grant the ancestor root, not the exact leaf: an extension
            // consumed for a leaf directory does not cover siblings the
            // engines open next, and re-acquiring per leaf churns leases.
            // The relative components are walked descriptor-by-descriptor
            // (O_NOFOLLOW) inside the grant, so containment is preserved.
            // Wallet descendant: leaf Cards grant, never Library ancestor.
            let cards = "/private/var/mobile/Library/Passes/Cards"
            if path == cards || path.hasPrefix(cards + "/") {
                return (.passes, try relativeComponents(path: path, inside: cards), route)
            }
            // Structural roots: exact root never acquires; deep paths
            // grant the first container below the root.
            for structural in ["/private/var/containers/Shared/SystemGroup",
                               "/private/var/containers/Bundle/Application"] {
                if path == structural {
                    throw SystemAccessError.acquisitionFailed(
                        route: route, code: -6,
                        reason: NSLocalizedString(
                            "files.locations.probe.root_unavailable", comment: ""))
                }
                if path.hasPrefix(structural + "/") {
                    let rest = path.dropFirst(structural.count + 1)
                    let first = rest.split(separator: "/").first.map(String.init) ?? ""
                    let container = structural + "/" + first
                    return (.privateDirectory(container),
                            try relativeComponents(path: path, inside: container), route)
                }
            }
            if let ancestor = ancestorRoot(for: path) {
                let canonical = path.hasPrefix("/var/")
                    ? "/private" + path : path
                let components = try relativeComponents(
                    path: canonical, inside: ancestor)
                return (.privateDirectory(ancestor), components, route)
            }
            return (.privateDirectory(path), [], route)
        case .passes(let rootPath):
            // Leaf Passes/Cards grant (upstream pattern); Library root
            // is refused on device and must not gate Wallet.
            let components = try relativeComponents(path: path, inside: rootPath)
            return (.passes, components, route)
        case .appGroup(let identifier, let rootPath):
            let components = try relativeComponents(path: path, inside: rootPath)
            return (.appGroup(identifier), components, .auto)
        case .systemGroup(let identifier, let rootPath):
            let components = try relativeComponents(path: path, inside: rootPath)
            return (.systemGroup(identifier), components, route)
        case .installedApps:
            // The list itself has no directory grant; each app's
            // bundle container is opened as its own location.
            throw SystemAccessError.invalidPath
        }
    }

    /// Ancestor roots an extension is consumed for. A path under one of
    /// these is granted at the root and reached by relative components;
    /// anything else keeps its exact path.
    static let ancestorRoots: [String] = [
        "/private/var/mobile/Library",
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Containers/Shared/AppGroup",
        "/private/var/containers/Shared/SystemGroup",
        "/private/var/containers/Bundle/Application"
    ]

    static func ancestorRoot(for path: String) -> String? {
        // /var spelling must match the /private/var roots, or a
        // save silently runs without its ancestor lease.
        let canonical = path.hasPrefix("/var/") ? "/private" + path : path
        return ancestorRoots.first { root in
            canonical == root || canonical.hasPrefix(root + "/")
        }
    }

    /// Runs `operation` under a freshly acquired ancestor lease when the
    /// file lives under a privileged root, so a save does not depend on a
    /// directory lease that may have expired while editing. Documents and
    /// unknown roots run without a lease, exactly as before.
    @MainActor
    static func withAncestorLease<T>(
        forFileAt url: URL,
        isInsideDocuments: Bool,
        operation: @MainActor () async throws -> T
    ) async throws -> T {
        let rawParent = url.deletingLastPathComponent().path
        let parent = rawParent.hasPrefix("/var/")
            ? "/private" + rawParent : rawParent
        guard !isInsideDocuments, ancestorRoot(for: parent) != nil else {
            return try await operation()
        }
        // System Group files save through the same named-container
        // target they were opened with, not a private-directory
        // grant of the exact path.
        let systemGroupPrefix =
            "/private/var/containers/Shared/SystemGroup/"
        let locationAccess: FileLocationAccess
        if parent.hasPrefix(systemGroupPrefix) {
            let identifier = parent.dropFirst(systemGroupPrefix.count)
                .split(separator: "/").first.map(String.init) ?? ""
            locationAccess = .systemGroup(
                identifier: identifier,
                rootPath: systemGroupPrefix + identifier)
        } else {
            locationAccess = .privateDirectory(rootPath: parent)
        }
        let lease = try await acquire(
            access: locationAccess,
            path: parent,
            using: AuthorizedSystemAccess(),
            route: SystemAccessRouteStore.shared.route
        )
        do {
            let result = try await operation()
            await lease.close()
            return result
        } catch {
            await lease.close()
            throw error
        }
    }

    /// Lexical containment: the path must be the root or a descendant, with
    /// no empty, "." or ".." components that could walk out of the location
    /// the user opened.
    static func validate(path: String, inside rootPath: String) throws {
        _ = try relativeComponents(path: path, inside: rootPath)
    }

    static func relativeComponents(path rawPath: String, inside rawRoot: String) throws -> [String] {
        let path = rawPath.hasPrefix("/var/") ? "/private" + rawPath : rawPath
        let rootPath = rawRoot.hasPrefix("/var/") ? "/private" + rawRoot : rawRoot
        guard path.hasPrefix("/"), rootPath.hasPrefix("/"),
              !path.contains("\0"), !rootPath.contains("\0")
        else { throw SystemAccessError.invalidPath }
        let root = rootPath.hasSuffix("/") && rootPath != "/"
            ? String(rootPath.dropLast())
            : rootPath
        if path == root { return [] }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { throw SystemAccessError.invalidPath }
        let components = path.dropFirst(prefix.count)
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        for component in components {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw SystemAccessError.invalidPath
            }
        }
        return components
    }

    /// Joins a child name onto an absolute directory path.
    static func childPath(parent: String, name: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }

    /// Validates a name the user typed for creation. Mirrors the engine's
    /// own rules so the sheet can fail fast with the same boundary.
    static func validateNewItemName(_ rawName: String) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains("\0"),
              !name.hasPrefix(".osmium-stage-")
        else { throw SystemAccessError.invalidPath }
        return name
    }
}

/// One row in a privileged directory listing.
struct PrivilegedEntry: Identifiable, Hashable, Sendable {
    let name: String
    let absolutePath: String
    let isDirectory: Bool
    let bytes: Int64
    let modifiedAt: Date

    var id: String { absolutePath }

    init(
        name: String,
        absolutePath: String,
        isDirectory: Bool,
        bytes: Int64,
        modifiedAt: Date
    ) {
        self.name = name
        self.absolutePath = absolutePath
        self.isDirectory = isDirectory
        self.bytes = bytes
        self.modifiedAt = modifiedAt
    }
}

@MainActor
@Observable
final class PrivilegedDirectoryModel {
    let locationAccess: FileLocationAccess
    let path: String

    private(set) var entries: [PrivilegedEntry] = []
    private(set) var isLoading = false
    private var reloadQueued = false
    private(set) var routeName: String?
    private(set) var writable: Bool?
    var errorMessage: String?
    var statusMessage: String?

    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    /// Held for as long as this directory is on the navigation stack, so an
    /// editor pushed above it still runs under the consumed extension.
    /// Dropping the lease releases the grant through `DirectoryGrant.deinit`.
    private var lease: (any AccessLease)?

    init(
        locationAccess: FileLocationAccess,
        path: String,
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared
    ) {
        self.locationAccess = locationAccess
        self.path = path
        self.access = access
        self.routes = routes
    }

    var title: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    func load() async {
        // Queue instead of dropping (stage 19): a create finishing
        // during pull-to-refresh must still refresh the listing.
        if isLoading {
            reloadQueued = true
            while isLoading {
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
            if reloadQueued {
                reloadQueued = false
                await load()
            }
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let (lease, listed) = try await withLease { lease in
                (lease, try await lease.list())
            }
            entries = listed.map { entry in
                PrivilegedEntry(
                    name: entry.file.relativePath,
                    absolutePath: PrivilegedDirectoryAccess.childPath(
                        parent: path,
                        name: entry.file.relativePath
                    ),
                    isDirectory: entry.isDirectory,
                    bytes: entry.file.bytes,
                    modifiedAt: entry.file.modifiedAt
                )
            }.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            routeName = lease.route.displayName
            writable = FileManager.default.isWritableFile(atPath: lease.workspaceRootURL.path)
            errorMessage = nil
        } catch is CancellationError {
            // Navigated away mid-load: not a failure verdict.
            return
        } catch {
            entries = []
            errorMessage = error.localizedDescription
        }
    }

    /// Creates a folder in this directory through the held lease. The
    /// caller shows `path` in the sheet, so where it lands is never a guess.
    func createFolder(named rawName: String) async -> String? {
        do {
            let name = try PrivilegedDirectoryAccess.validateNewItemName(rawName)
            guard !entries.contains(where: { $0.name == name }) else {
                throw SystemAccessError.alreadyExists
            }
            try await withLease { lease in
                try await lease.createDirectory(name: name)
            }
            statusMessage = nil
            await load()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Creates a text file through the engine's staged write + exclusive
    /// create, refusing to overwrite an existing entry.
    func createTextFile(named rawName: String, content: String) async -> String? {
        do {
            let name = try PrivilegedDirectoryAccess.validateNewItemName(rawName)
            guard !entries.contains(where: { $0.name == name }) else {
                throw SystemAccessError.alreadyExists
            }
            let data = Data(content.utf8)
            try await withLease { lease in
                let staged = try await lease.writeStagedFile(
                    data: data,
                    transactionID: UUID()
                )
                do {
                    let verified = try await lease.verifyStagedFile(
                        stagedRelativePath: staged
                    )
                    guard verified.sha256 == TextDiffEngine.sha256Hex(data),
                          verified.bytes == Int64(data.count)
                    else { throw SystemAccessError.invalidPath }
                    // Exclusive create: a file that appeared after the
                    // listing must not be clobbered by the staged replace.
                    try await lease.atomicCreateExclusive(
                        stagedRelativePath: staged,
                        targetRelativePath: name
                    )
                } catch {
                    await lease.removeStagedFile(stagedRelativePath: staged)
                    throw error
                }
            }
            statusMessage = nil
            await load()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func currentLease() async throws -> any AccessLease {
        if let lease, !(await lease.isEnded) { return lease }
        lease = nil
        let acquired = try await PrivilegedDirectoryAccess.acquire(
            access: locationAccess,
            path: path,
            using: access,
            route: routes.route,
            allowTransientRetry: true
        )
        lease = acquired
        return acquired
    }

    /// Runs `operation` under the held lease, re-acquiring once when the
    /// lease expired or was closed underneath us (15-minute lifetime), so
    /// a directory left open does not become permanently unusable.
    private func withLease<T>(
        _ operation: @MainActor (any AccessLease) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(try await currentLease())
        } catch SystemAccessError.expired, SystemAccessError.closed {
            lease = nil
            return try await operation(try await currentLease())
        }
    }
}

/// Launch-time privileged access check for the Home banner. Real
/// acquisition + listing probes across independent areas through the
/// existing engine, so partial privilege is reported as partial instead
/// of a binary granted/not-granted verdict from one directory.
@MainActor
@Observable
final class PrivilegedAccessModel {
    enum State: Equatable, Sendable {
        case checking
        case granted(routeName: String)
        /// Some areas work and some do not: the certificate clearly
        /// grants something, so a bundle-ID reinstall prescription would
        /// be wrong. Area names are proper nouns, shown as-is.
        /// `unverifiedAreas` were cancelled or timed out before a real
        /// verdict; they are neither granted nor denied.
        /// `reachableAreas` were granted by the daemon but listing the
        /// root failed (device 2026-12-26: Library and MobileGestalt
        /// grants landed while root listing was refused). Reachable is
        /// proven access, so it is never reported as denied; it is also
        /// not all-green, because browsing that root will not work.
        case partial(
            grantedAreas: [String],
            reachableAreas: [String],
            deniedAreas: [String],
            unverifiedAreas: [String]
        )
        /// No area granted yet, but at least one probe never reached a
        /// verdict (cancelled / timed out), so "not granted" — and the
        /// reinstall prescription that comes with it — would be a guess.
        case unverified(deniedAreas: [String], unverifiedAreas: [String], message: String)
        case notGranted(message: String)
    }

    private(set) var state: State = .checking
    /// Last line of the bridge diagnostics log in Documents, when present.
    private(set) var lastLogLine: String?

    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    private let documentsRootURL: URL?
    /// Injectable for tests; production shares one cache app-wide.
    var probeCache = PrivilegedProbeCache()

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        documentsRootURL: URL? = nil
    ) {
        self.access = access
        self.routes = routes
        self.documentsRootURL = documentsRootURL
    }

    private var isChecking = false
    private var checkRoundGeneration: Int?
    private var pendingCheckRecheck = false

    func check(force: Bool = false) async {
        guard !isChecking else {
            if probeCache.currentGeneration != checkRoundGeneration {
                pendingCheckRecheck = true
                state = .checking
            }
            return
        }
        // Join-or-claim loop, same discipline as probeAll: one
        // banner round at a time across instances; force after
        // joining claims a sequential fresh round.
        while true {
            if !force, let cached = probeCache.bannerState() {
                state = cached
                return
            }
            isChecking = true
            state = .checking
            // Shield the probe from caller cancellation. The banner's
            // SwiftUI `.task` is cancelled whenever the view disappears or
            // its identity changes; device evidence 2026-12-25 showed that
            // cancellation landing mid-probe converted already-granted
            // areas (Library, App Groups — grants visible in the bridge
            // log) into a latched total-failure verdict carrying
            // CancellationError. An unstructured task does not inherit
            // cancellation, so the probe always reaches a real per-area
            // verdict and the banner never latches a cancelled state.
            let generation = probeCache.currentGeneration
            checkRoundGeneration = generation
            let claim = probeCache.claimBannerTask {
                await self.performCheck(generation: generation)
            }
            if claim.claimed {
                await claim.task.value
                probeCache.clearBannerTask(id: claim.id)
                isChecking = false
                if pendingCheckRecheck,
                   probeCache.currentGeneration != generation {
                    pendingCheckRecheck = false
                    continue
                }
                pendingCheckRecheck = false
                return
            }
            await claim.task.value
            isChecking = false
            if pendingCheckRecheck,
               probeCache.currentGeneration != generation {
                pendingCheckRecheck = false
                continue
            }
            pendingCheckRecheck = false
            if !force, let cached = probeCache.bannerState() {
                state = cached
                return
            }
        }
    }

    private enum ProbeKind {
        case location(FileLocationAccess, path: String)
    }

    private func performCheck(generation: Int) async {
        // Probe a subset of independent areas: a single Library result
        // cannot distinguish "no privilege at all" from "partial
        // privilege", and the remedies for those are different.
        // MobileGestalt is probed through its dedicated system-group
        // target (the exact cache container the MG engine acquires),
        // not the SystemGroup ancestor root: on device the ancestor
        // root gets no scope at all while the cache container itself
        // is reachable, so the root probe reported a false denial.
        // Exploit-scope areas only (Yuhao 2026-12-26): the Library
        // root listing and the MobileGestalt container are not
        // what the exploit grants as a whole, so gating the banner
        // on them called a complete grant "incomplete". SpringBoard
        // and Preferences are the Library subtrees engines use.
        let probes: [(name: String, kind: ProbeKind)] = [
            ("SpringBoard", .location(
                .privateDirectory(rootPath: "/private/var/mobile/Library/SpringBoard"),
                path: "/private/var/mobile/Library/SpringBoard")),
            ("Preferences", .location(
                .privateDirectory(rootPath: "/private/var/mobile/Library/Preferences"),
                path: "/private/var/mobile/Library/Preferences")),
            ("App Groups", .location(
                .privateDirectory(rootPath: "/private/var/mobile/Containers/Shared/AppGroup"),
                path: "/private/var/mobile/Containers/Shared/AppGroup")),
            ("Wallet Passes", .location(
                .passes(rootPath: "/private/var/mobile/Library/Passes/Cards"),
                path: "/private/var/mobile/Library/Passes/Cards")),
            ("App Data", .location(
                .privateDirectory(rootPath: "/private/var/mobile/Containers/Data/Application"),
                path: "/private/var/mobile/Containers/Data/Application"))
        ]
        var granted: [String] = []
        var reachable: [String] = []
        var denied: [String] = []
        var unverified: [String] = []
        var transient: Set<String> = []
        var routeName: String?
        var firstFailure: String?
        for probe in probes {
            do {
                let lease = try await acquire(probe.kind)
                do {
                    _ = try await lease.list()
                    if routeName == nil { routeName = lease.route.displayName }
                    await lease.close()
                    granted.append(probe.name)
                } catch {
                    await lease.close()
                    // Grant landed, listing failed: reachable, not
                    // denied. Only cancellation / transient daemon
                    // load is no verdict at all.
                    if !Self.isListPermissionRefusal(error) {
                        // Cancellation/transient and every non-
                        // permission list error: no verdict, never
                        // a structural reachable pinned for 300s.
                        transient.insert(probe.name)
                        unverified.append(probe.name)
                    } else {
                        if routeName == nil {
                            routeName = lease.route.displayName
                        }
                        reachable.append(probe.name)
                    }
                    if firstFailure == nil {
                        firstFailure = error.localizedDescription
                    }
                }
            } catch is CancellationError {
                transient.insert(probe.name)
                // A cancelled sub-probe (timeout race loser, engine
                // cancellation check after a grant) is no verdict at
                // all: record this area unverified, never let it flip
                // granted areas or surface as the overall error.
                unverified.append(probe.name)
            } catch SystemAccessError.timedOut {
                transient.insert(probe.name)
                unverified.append(probe.name)
                if firstFailure == nil {
                    firstFailure = SystemAccessError.timedOut.localizedDescription
                }
            } catch {
                if Self.isTransient(error) {
                    // Daemon-load failure is no verdict: unverified,
                    // never a hard denial / reinstall verdict.
                    transient.insert(probe.name)
                    unverified.append(probe.name)
                } else {
                    denied.append(probe.name)
                }
                if firstFailure == nil { firstFailure = error.localizedDescription }
            }
        }
        state = Self.aggregate(
            granted: granted,
            reachable: reachable,
            denied: denied,
            unverified: unverified,
            routeName: routeName ?? routes.route.displayName,
            firstFailure: firstFailure ?? ""
        )
        // Transient verdicts cache briefly only: a loaded daemon
        // must not pin an unverified banner for the full TTL, nor
        // be re-probed on every appearance.
        probeCache.storeBanner(
            state, generation: generation,
            ttl: transient.isEmpty ? PrivilegedProbeCache.ttl
                                   : PrivilegedProbeCache.transientTTL)
        lastLogLine = readLastLogLine()
    }

    private func acquire(_ kind: ProbeKind) async throws -> any AccessLease {
        switch kind {
        case .location(let locationAccess, let path):
            return try await PrivilegedDirectoryAccess.acquire(
                access: locationAccess,
                path: path,
                using: access,
                route: routes.route
            )
        }
    }

    /// Grant landed but listing was refused on permission grounds
    /// (EPERM/EACCES, mapped to permissionDenied by the workspace):
    /// the only list failure that proves reachable-not-listable.
    nonisolated static func isListPermissionRefusal(_ error: any Error) -> Bool {
        switch error {
        case SystemAccessError.permissionDenied:
            return true
        case SystemAccessError.posix(let code):
            return code == EPERM || code == EACCES
        default:
            return false
        }
    }

    /// Daemon-load failures that say nothing about the grant itself:
    /// timeouts and bridge codes -2 (VoiceShortcuts did not answer),
    /// -6 (daemon refused) and -44 (MG race lost).
    nonisolated static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case SystemAccessError.timedOut:
            return true
        case SystemAccessError.acquisitionFailed(_, let code, _):
            return [-2, -6, -44].contains(code)
        default:
            return false
        }
    }

    /// Pure aggregation, split out so tests can pin every combination.
    /// The reinstall-with-certificate-ID verdict (`notGranted`) is only
    /// reached when every area was really probed and really denied.
    static func aggregate(
        granted: [String],
        reachable: [String] = [],
        denied: [String],
        unverified: [String],
        routeName: String,
        firstFailure: String
    ) -> State {
        // All-green only when every area granted AND listed; a
        // reachable-but-not-listable area keeps the banner partial.
        if !granted.isEmpty && denied.isEmpty && unverified.isEmpty
            && reachable.isEmpty {
            return .granted(routeName: routeName)
        }
        // Partial needs fresh proven access (granted or reachable)
        // in this round; stale grants never resurrect a verdict.
        if !granted.isEmpty || !reachable.isEmpty {
            return .partial(
                grantedAreas: granted,
                reachableAreas: reachable,
                deniedAreas: denied,
                unverifiedAreas: unverified
            )
        }
        if !unverified.isEmpty {
            return .unverified(
                deniedAreas: denied,
                unverifiedAreas: unverified,
                message: firstFailure
            )
        }
        return .notGranted(message: firstFailure)
    }

    private func readLastLogLine() -> String? {
        guard let documentsRootURL else { return nil }
        let logURL = documentsRootURL.appendingPathComponent("osmium-system-access.log")
        // Seek-read only the tail: the bridge log is append-only and
        // unbounded; reading it whole on the main actor grows with it.
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tail: UInt64 = 8192
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text.split(separator: "\n").last.map(String.init)
    }
}
