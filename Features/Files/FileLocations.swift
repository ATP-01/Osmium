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
    /// Display policy (Yuhao): unverified privileged locations
    /// show the green writable badge. This catalog property
    /// is the policy point, passed explicitly by callers
    /// (audit R2, gate L5). (The configuration-profiles entry
    /// that used to be the exception was removed in 0.3.9 at
    /// Yuhao's direction; its access code stays below for a
    /// possible restore.)
    var allowsAssumedWritable: Bool { true }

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
                id: "installed-apps",
                titleKey: "files.locations.installed_apps",
                systemImage: "shippingbox.fill",
                // 0.3.10: opens data containers; show that path.
                displayPath: "/private/var/mobile/Containers/Data/Application",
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

/// Write evidence for a location. Read success never proves write
/// permission (Yuhao, 2026-12-27): `verified` requires an actual
/// probe write + readback + cleanup, or a real user write receipt.
/// Privileged system directories are never probe-written (polluting
/// Preferences/SpringBoard/Wallet to earn a label is worse than an
/// honest unverified).
///
/// Attempt permission comes from the lease's own `AccessAction`
/// capability evidence, never from a plain-path `isWritableFile`
/// check: the consumed extension may not cover the plain path, so
/// that check reported `readOnly` for directories the lease could
/// write — and `readOnly` disabled creation, so verified could
/// never be earned (deadlock). Unknown capability means "attempt
/// allowed, fail with the system's real error"; `readOnly` is
/// reported only after a real write attempt was denied.
enum LocationWriteState: Equatable, Sendable {
    case verified
    /// Privileged location acquired + listed, no write
    /// attempted yet. Yuhao (2026-12-28): these all accept
    /// writes on device, show the green readable·writable
    /// badge (audit G2/A4). This
    /// is a display policy, not evidence: a real write
    /// failure downgrades to `unverified`/`readOnly`.
    case assumedWritable
    /// Write attempted (or sandbox-probed) and not confirmed:
    /// grey readable·write-unverified, never green.
    case unverified
    case readOnly

    var labelKey: String {
        switch self {
        case .verified, .assumedWritable:
            "files.locations.probe.readable_writable"
        case .unverified:
            "files.locations.probe.readable_write_unverified"
        case .readOnly: "files.locations.probe.readable"
        }
    }

    var showsWritableBadge: Bool {
        self == .verified || self == .assumedWritable
    }

    /// Display policy: an unverified privileged location
    /// shows assumed-writable when the caller allows it.
    /// The catalog is the policy point:
    /// `FileLocation.allowsAssumedWritable` derives the flag
    /// from the location, and callers
    /// pass it through explicitly from there (audit R2).
    func assumingWritable(
        allowed: Bool
    ) -> LocationWriteState {
        guard self == .unverified, allowed else { return self }
        return .assumedWritable
    }

    /// Lease capability evidence -> write state. A capability is
    /// `verified`/`denied` only after a real operation under the
    /// lease; anything else stays honestly unverified.
    static func from(capabilities: [AccessAction: AccessCapability]) -> LocationWriteState {
        switch capabilities[.write] {
        case .some(.verified): return .verified
        case .some(.denied): return .readOnly
        case .some(.unknown), nil: return .unverified
        }
    }
}

/// Stable identity for one Home-banner probe area. Identity and
/// logic (Wallet evidence) key off the case, never
/// off the display string; `displayName` is localized presentation
/// only and may change wording/locale without breaking coupling.
enum PrivilegedProbeArea: String, CaseIterable, Sendable {
    case springBoard
    case preferences
    case appGroups
    case walletPasses
    case appData

    var displayName: String {
        switch self {
        case .springBoard:
            return NSLocalizedString("files.locations.springboard", comment: "")
        case .preferences:
            return NSLocalizedString("files.locations.preferences", comment: "")
        case .appGroups:
            return NSLocalizedString("files.locations.app_group_containers", comment: "")
        case .walletPasses:
            return NSLocalizedString("files.locations.passes_cards", comment: "")
        case .appData:
            return NSLocalizedString("files.locations.app_data_containers", comment: "")
        }
    }
}

/// Result of really asking the engine for a location. A location is only
/// called readable after a listing succeeded; write state follows
/// `LocationWriteState` evidence rules; failures keep the engine's
/// own error text.
enum FileLocationProbe: Equatable, Sendable {
    case notProbed
    case probing
    case available(routeName: String?, writeState: LocationWriteState, entryCount: Int)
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

/// Real probe-round progress (0.3.9). `waitingForTurn` is the
/// queued-behind-banner phase: indeterminate, because this
/// round has not started asking the daemon yet.
struct ProbeProgress: Equatable, Sendable {
    var completed: Int
    var total: Int
    var currentTitle: String?
    var waitingForTurn: Bool
}

@MainActor
@Observable
final class FileLocationsModel {
    let locations: [FileLocation]
    private(set) var probes: [String: FileLocationProbe] = [:]
    private(set) var isProbing = false
    private(set) var probeProgress: ProbeProgress?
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
            // Installed-apps row mirrors app-data verdict; exclude
            // to avoid double-counting it here.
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
    nonisolated static let structurallyUnavailableIDs: Set<String> = []

    /// Locations probed only when the user opens them, never in
    /// the automatic home/files round (0.3.8): installed apps
    /// (CSStore scan). (Configuration profiles joined this set
    /// in 0.3.8 and its entry was removed entirely in 0.3.9.)
    nonisolated static let onDemandProbeIDs: Set<String> = [
        "installed-apps"
    ]

    /// Cache replay must not overwrite a manually-obtained
    /// on-demand verdict with the round's .notProbed
    /// placeholder (Gemini R2 P3-1). Pure over its inputs
    /// and the immutable ID set, so nonisolated: callers
    /// and tests need no MainActor hop (Swift 6).
    /// Note: nothing yet writes a manual on-demand verdict
    /// back into `probes` when the user opens installed
    /// apps (that page owns its scan), so the row badge
    /// stays .notProbed after a manual open until a
    /// write-back seam is added.
    nonisolated static func mergeCachedProbes(
        _ cached: [String: FileLocationProbe],
        preserving current: [String: FileLocationProbe]
    ) -> [String: FileLocationProbe] {
        var merged = cached
        for id in onDemandProbeIDs {
            if let verdict = current[id], verdict != .notProbed {
                merged[id] = verdict
            }
        }
        return merged
    }

    /// Locations this round will actually probe (on-demand
    /// and structural roots excluded): the progress total.
    var probeTotal: Int {
        locations.filter {
            !Self.structurallyUnavailableIDs.contains($0.id)
                && !Self.onDemandProbeIDs.contains($0.id)
        }.count
    }

    func probeAll(force: Bool = false) async {
        // Gemini R2 P3-1: force resets on-demand verdicts
        // synchronously at entry, not whenever the queued
        // round eventually runs — a stale manual verdict
        // must not pose as current behind a joined round.
        if force {
            for id in Self.onDemandProbeIDs {
                probes[id] = .notProbed
            }
        }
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
                    && !Self.onDemandProbeIDs.contains(location.id) {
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
                probes = Self.mergeCachedProbes(cached, preserving: probes)
                return
            }
            let generation = probeCache.currentGeneration
            probeRoundGeneration = generation
            probeProgress = ProbeProgress(
                completed: 0, total: probeTotal,
                currentTitle: nil, waitingForTurn: true)
            // Mark probing at claim/join time, not when the round
            // starts: queued behind a banner round (or joining
            // another model's round) must not present old-route
            // verdicts as current (stage 13).
            for location in locations
            where !Self.structurallyUnavailableIDs.contains(location.id)
                && !Self.onDemandProbeIDs.contains(location.id) {
                probes[location.id] = .probing
            }
            let claim = probeCache.claimLocationsTask {
                await self.performProbeAll(generation: generation, force: force)
            }
            if claim.claimed {
                isProbing = true
                await claim.task.value
                probeCache.clearLocationsTask(id: claim.id)
                isProbing = false
                probeProgress = nil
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
            probeProgress = nil
            if pendingProbeRecheck,
               probeCache.currentGeneration != generation {
                pendingProbeRecheck = false
                continue
            }
            pendingProbeRecheck = false
            if !force {
                if let cached = probeCache.locationProbes() {
                    probes = Self.mergeCachedProbes(
                        cached, preserving: probes)
                    return
                }
                // Joined round left no cached verdict (transient or
                // generation-cleared): loop to claim a fresh round
                // instead of returning verdict-less.
            }
        }
    }

    private func performProbeAll(generation: Int, force: Bool) async {
        // No stale verdict presented as current during re-probe.
        for location in locations
        where !Self.structurallyUnavailableIDs.contains(location.id)
            && !Self.onDemandProbeIDs.contains(location.id) {
            probes[location.id] = .probing
        }
        // Med2, same discipline as the banner/app-root rounds:
        // once an acquisition fails transiently (bridge busy /
        // VoiceShortcuts not answering, -2; timeout; daemon load
        // -6/-44; EMFILE/ENFILE), the daemon has just said it
        // cannot answer, and acquiring every remaining distinct
        // root this round only hammers it. Remaining daemon-backed
        // locations are unverified without an acquisition; hard
        // refusals continue as before, and sandbox-served rows
        // (Documents, own App Group) never ask the daemon, so
        // they still probe. A list-stage failure after a landed
        // grant does not stop the round — children of the same
        // ancestor grant are served from cache with no daemon
        // ask and may still prove the partial grant (Library
        // fallback below) — except a transient list failure
        // (stage 14): EMFILE/ENFILE needs descriptors for every
        // remaining root, and -2/timeout is the same
        // not-answering daemon the banner/app-root rounds stop
        // on; distinct remaining roots would only re-ask it.
        var transientStopMessage: String?
        // Ancestor whose grant already landed when a
        // list-stage timeout stopped the round: children
        // of that same grant are cache-served (no daemon
        // ask) and may still prove the Library partial
        // fallback, so they alone continue.
        var transientStopAncestor: String?
        // System Group extras probe last (stage 19): they are
        // best-effort (their transient failure neither pins the
        // cache TTL nor suppresses the certificate banner), so
        // a MobileGestalt -44 race must not transient-stop the
        // round before Wallet Passes — a core area — is probed.
        // Display order is the catalog's; probe order is not.
        let probeOrder = locations.filter {
            if case .systemGroup = $0.access { return false }
            return true
        } + locations.filter {
            if case .systemGroup = $0.access { return true }
            return false
        }
        var probeDone = 0
        probeProgress = ProbeProgress(
            completed: 0, total: probeTotal,
            currentTitle: nil, waitingForTurn: false)
        for location in probeOrder {
            if Self.structurallyUnavailableIDs.contains(location.id) {
                probes[location.id] = .unavailable(
                    message: NSLocalizedString(
                        "files.locations.probe.root_unavailable", comment: "")
                )
                continue
            }
            // On-demand locations (installed apps CSStore
            // scan) probe on open only; probing them every
            // round hammers the daemon for a list nobody
            // asked to see yet (0.3.8).
            if Self.onDemandProbeIDs.contains(location.id) {
                // Preserve a manually-obtained on-demand
                // verdict; only a first round or an explicit
                // force resets it (Gemini R1 P3-8).
                if force || probes[location.id] == nil {
                    probes[location.id] = .notProbed
                }
                continue
            }
            if let transientStopMessage,
               Self.isDaemonBacked(location.access),
               !Self.sharesAncestorGrant(
                   location, with: transientStopAncestor) {
                probes[location.id] = .unverified(
                    message: transientStopMessage)
                // Skipped by transient stop still counts as
                // decided this round: progress stays monotonic
                // to total/total instead of stalling.
                probeDone += 1
                probeProgress = ProbeProgress(
                    completed: probeDone, total: probeTotal,
                    currentTitle: NSLocalizedString(
                        location.titleKey, comment: ""),
                    waitingForTurn: false)
                continue
            }
            probes[location.id] = .probing
            probeProgress = ProbeProgress(
                completed: probeDone, total: probeTotal,
                currentTitle: NSLocalizedString(
                    location.titleKey, comment: ""),
                waitingForTurn: false)
            let outcome = await probeOutcome(location)
            probes[location.id] = outcome.probe
            probeDone += 1
            probeProgress = ProbeProgress(
                completed: probeDone, total: probeTotal,
                currentTitle: NSLocalizedString(
                    location.titleKey, comment: ""),
                waitingForTurn: false)
            if outcome.stopRound,
               case .unverified(let message) = outcome.probe {
                transientStopMessage = message
                transientStopAncestor =
                    outcome.continueSameAncestor
                    ? PrivilegedDirectoryAccess
                        .ancestorRoot(for: location.openPath)
                    : nil
            }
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
                guard id != "mobilegestalt-container"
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

    /// Locations whose probe asks the acquisition daemon.
    /// Documents and the own App Group are sandbox-served.
    private static func isDaemonBacked(
        _ access: FileLocationAccess
    ) -> Bool {
        switch access {
        case .privateDirectory, .passes, .systemGroup:
            return true
        case .documents, .appGroup, .installedApps:
            return false
        }
    }

    /// Same ancestor grant as the location whose
    /// list-stage timeout stopped the round: probing it
    /// is served from the landed grant's cache, never a
    /// fresh daemon ask. Passes/SystemGroup targets are
    /// distinct grants and never share.
    private static func sharesAncestorGrant(
        _ location: FileLocation, with ancestor: String?
    ) -> Bool {
        guard let ancestor,
              case .privateDirectory = location.access
        else { return false }
        return PrivilegedDirectoryAccess
            .ancestorRoot(for: location.openPath) == ancestor
    }

    func probe(_ location: FileLocation) async -> FileLocationProbe {
        await probeOutcome(location).probe
    }

    /// `stopRound` is true only for a transient failure on a
    /// daemon-backed location: acquire-stage, or list-stage
    /// transient (see performProbeAll).
    /// `continueSameAncestor` is true only for a list-stage
    /// daemon-not-answering failure (timeout/-2/-6/-44)
    /// after the grant landed: same-ancestor children are
    /// cache-served and may prove the partial fallback.
    /// Descriptor exhaustion (EMFILE/ENFILE) never
    /// continues — the cache walk needs descriptors too.
    private func probeOutcome(
        _ location: FileLocation
    ) async -> (probe: FileLocationProbe, stopRound: Bool,
                continueSameAncestor: Bool) {
        switch location.access {
        case .documents:
            return (probeDocuments(), false, false)
        case .privateDirectory, .passes, .appGroup, .systemGroup:
            return await probePrivileged(location)
        case .installedApps:
            return (.notProbed, false, false)
        }
    }

    private func probeDocuments() -> FileLocationProbe {
        do {
            let entries = try FileManager.default.contentsOfDirectory(
                atPath: documentsRootURL.path
            )
            return .available(
                routeName: nil,
                writeState: Self.probeSandboxWrite(in: documentsRootURL),
                entryCount: entries.count
            )
        } catch {
            return .unavailable(message: error.localizedDescription)
        }
    }

    /// Own sandbox only: write a unique temp file, read it back,
    /// compare, delete it. Anything short of that is not verified.
    static func probeSandboxWrite(in directory: URL) -> LocationWriteState {
        let probe = directory.appendingPathComponent(
            ".osmium-write-probe-\(UUID().uuidString)")
        let payload = Data("osmium-write-probe".utf8)
        do {
            try payload.write(to: probe, options: .withoutOverwriting)
        } catch {
            // Only a permission refusal proves read-only; a
            // full disk or transient IO error proves nothing
            // about write permission.
            let nsError = error as NSError
            let posixCode = (nsError.userInfo[NSUnderlyingErrorKey]
                as? NSError)?.code
            if nsError.code == NSFileWriteNoPermissionError
                || nsError.code == NSFileReadNoPermissionError
                || posixCode == Int(EACCES)
                || posixCode == Int(EPERM)
                || posixCode == Int(EROFS) {
                return .readOnly
            }
            return .unverified
        }
        let readback = try? Data(contentsOf: probe)
        // Cleanup is part of the probe: a leftover probe file
        // in Documents is pollution, not a verified write.
        let removed: Bool
        do {
            try FileManager.default.removeItem(at: probe)
            removed = true
        } catch {
            removed = false
        }
        guard removed, readback == payload else {
            return .unverified
        }
        return .verified
    }

    private func probePrivileged(
        _ location: FileLocation
    ) async -> (probe: FileLocationProbe, stopRound: Bool,
                continueSameAncestor: Bool) {
        do {
            let lease = try await PrivilegedDirectoryAccess.acquire(
                access: location.access,
                path: location.openPath,
                using: access,
                route: routes.route
            )
            do {
                let entries = try await lease.list()
                // Access check only — never probe-write a system
                // directory to earn a label, and never judge write
                // by a plain path the extension may not cover.
                // The lease was acquired with the write action;
                // its capability is unknown until a real attempt,
                // so this reports unverified (attempt allowed).
                let writeState = LocationWriteState.from(
                    capabilities: await lease.capabilities)
                    .assumingWritable(
                        allowed: location.allowsAssumedWritable)
                let routeName = lease.route.displayName
                await lease.close()
                return (.available(
                    routeName: routeName,
                    writeState: writeState,
                    entryCount: entries.count
                ), false, false)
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
                    // List-stage failure: the grant landed, so
                    // sibling/child probes may still be served
                    // from the ancestor cache without a daemon
                    // ask; do not stop the round — except a
                    // transient list failure (stage 14):
                    // EMFILE/ENFILE exhausts the descriptor walk
                    // a cache-served sibling still needs, and
                    // -2/timeout/-6/-44 is the not-answering
                    // daemon distinct remaining roots would
                    // re-ask. Banner/app-root rounds stop on
                    // the same errors; locations now match.
                    let daemonBacked = Self
                        .isDaemonBacked(location.access)
                    return (.unverified(
                        message: SystemAccessErrorPresentation
                            .present(error, target: location.access)
                            .alertText),
                        daemonBacked && PrivilegedAccessModel
                            .isTransient(error),
                        daemonBacked && PrivilegedAccessModel
                            .isDaemonNotAnswering(error))
                }
                return (.partial(message: String(
                    format: NSLocalizedString(
                        "files.locations.probe.granted_not_listable_format",
                        comment: ""),
                    SystemAccessErrorPresentation
                        .present(error, target: location.access)
                        .alertText)), false, false)
            }
        } catch {
            if error is CancellationError {
                return (.unverified(
                    message: SystemAccessErrorPresentation
                        .present(error, target: location.access)
                        .alertText),
                    false, false)
            }
            if PrivilegedAccessModel.isTransient(error) {
                // Acquire-stage: no grant landed, so
                // same-ancestor children would re-ask the
                // daemon — full stop, no continuation.
                return (.unverified(
                    message: SystemAccessErrorPresentation
                        .present(error, target: location.access)
                        .alertText),
                    Self.isDaemonBacked(location.access),
                    false)
            }
            return (.unavailable(
                message: SystemAccessErrorPresentation
                    .present(error, target: location.access)
                    .alertText),
                false, false)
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
            // Cancellation is not a refusal (stage 38): the
            // leaf retry below would re-ask the daemon for a
            // caller that already went away.
            if error is CancellationError { throw error }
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
                case .acquisitionFailed(_, let code, let reason)
                    where code == -2 || code == -6
                        || code == -10 || code == -44:
                    // Transient daemon-load codes (incl. -2
                    // not-answering, Gemini R1 P2-6): no leaf
                    // retry (double daemon ask under load,
                    // probes too). Sole exception: Wallet
                    // leaf -2 on a user tap gets one backed-off
                    // retry past the 5s negative cache
                    // (device 2026-12-27, worked before).
                    // Gemini R2 P2-1: only a non-backoff -2
                    // may retry — a genuine not-answering -2
                    // armed the 60s backoff, so sleeping 6s
                    // only converts it to -10. Deadline -2
                    // (bridge marker in reason, same marker
                    // the negative cache keys off) armed
                    // nothing and keeps the retry.
                    guard code == -2, allowTransientRetry,
                          reason.localizedCaseInsensitiveContains(
                              "deadline"),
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
                case .posix(let code)
                    where code == EMFILE || code == ENFILE:
                    // Descriptor exhaustion: a leaf retry needs
                    // descriptors too and proves nothing.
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
                    // -9 (outside every root), not -6: -6 is
                    // the daemon-timeout code, and the
                    // presentation/transient layers read it as
                    // "retry later" for a root that can never
                    // acquire (gate stage 4).
                    throw SystemAccessError.acquisitionFailed(
                        route: route, code: -9,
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
    let allowsAssumedWritable: Bool

    private(set) var entries: [PrivilegedEntry] = []
    private(set) var isLoading = false
    /// Load phase for stage text (0.3.9): one acquire + one
    /// list, no countable total, so indeterminate by design.
    enum LoadStage: Equatable, Sendable {
        case acquiring
        case listing
    }
    private(set) var loadStage: LoadStage?
    private var reloadQueued = false
    private(set) var routeName: String?
    private(set) var writeState: LocationWriteState?
    var errorMessage: String?
    /// Structured form of the load failure (localized
    /// headline/explanation + folded technical detail).
    private(set) var errorPresentation:
        SystemAccessErrorPresentation?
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
        // Opt-in green: a caller that forgets the flag gets
        // grey unverified, never assumed-writable (gate L1).
        allowsAssumedWritable: Bool = false,
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared
    ) {
        self.locationAccess = locationAccess
        self.path = path
        self.allowsAssumedWritable = allowsAssumedWritable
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
        errorPresentation = nil
        loadStage = .acquiring
        defer {
            isLoading = false
            loadStage = nil
        }
        do {
            let (lease, listed) = try await withLease { lease in
                self.loadStage = .listing
                return (lease, try await lease.list())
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
            // Listing proves read only; a previous verified write
            // in this directory stays verified across reloads.
            // Otherwise the lease's write capability decides:
            // unknown stays unverified with creation allowed, so
            // a plain-path check can no longer deadlock the
            // directory out of ever earning verified.
            // Only a fresh/assumed state re-derives from the
            // lease: verified stays, and a real write failure
            // (unverified/readOnly) is sticky across reloads —
            // re-deriving would repaint it green (audit A4).
            if writeState == nil || writeState == .assumedWritable {
                let fromLease = LocationWriteState.from(
                    capabilities: await lease.capabilities)
                // Capability-verified means a write op succeeded
                // under this lease, but this model's `verified`
                // requires write + readback (create paths set it
                // themselves); a bare listing must not promote
                // past assumed.
                writeState = (fromLease == .verified
                    ? .unverified : fromLease)
                    .assumingWritable(
                        allowed: allowsAssumedWritable)
            } else if writeState == .unverified {
                // A lease whose write capability is now denied
                // is stronger evidence than the sticky
                // unverified from an earlier failure: read-only
                // overrides it (audit R2). Nothing else
                // re-derives — a reload must not repaint a
                // downgrade green.
                let fromLease = LocationWriteState.from(
                    capabilities: await lease.capabilities)
                if fromLease == .readOnly {
                    writeState = .readOnly
                }
            }
            errorMessage = nil
            errorPresentation = nil
        } catch is CancellationError {
            // Navigated away mid-load: not a failure verdict.
            return
        } catch {
            entries = []
            // Inline card carries the localized presentation;
            // errorMessage keeps the raw diagnostic for any
            // caller that still reads it, but the view no
            // longer mirrors load failures into an alert.
            errorPresentation = SystemAccessErrorPresentation
                .present(error, target: locationAccess)
            errorMessage = error.localizedDescription
        }
    }

    /// Creates a folder in this directory through the held lease. The
    /// caller shows `path` in the sheet, so where it lands is never a guess.
    func createFolder(named rawName: String) async -> String? {
        // Name validation / collision are not write evidence:
        // a typo must not downgrade a verified write state.
        let name: String
        do {
            name = try PrivilegedDirectoryAccess.validateNewItemName(rawName)
            guard !entries.contains(where: { $0.name == name }) else {
                throw SystemAccessError.alreadyExists
            }
        } catch {
            if case SystemAccessError.alreadyExists = error {
                await load()
            }
            return SystemAccessErrorPresentation
                .present(error, target: locationAccess).alertText
        }
        do {
            // Verified only after write + readback hit. A
            // readback miss/error/cancel is NOT success (Grok R2
            // Med6): the folder may exist, but reporting nil
            // would claim a confirmed create we never confirmed.
            // Cancellation propagates out of the readback instead
            // of being swallowed by try? into a false success.
            let readBack: Bool
            do {
                readBack = try await withLease { lease in
                    try await lease.createDirectory(name: name)
                    do {
                        let listed = try await lease.list()
                        return listed.contains {
                            $0.file.relativePath == name && $0.isDirectory
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Readback IO/expiry after the create
                        // landed: unconfirmed (false below), and
                        // swallowing here stops withLease retrying
                        // the create into alreadyExists.
                        return false
                    }
                }
            } catch is CancellationError {
                writeState = .unverified
                await load()
                return SystemAccessErrorPresentation
                    .present(CancellationError()).alertText
            }
            statusMessage = nil
            writeState = readBack ? .verified : .unverified
            await load()
            return readBack ? nil : NSLocalizedString(
                "files.create.readback_unconfirmed", comment: "")
        } catch {
            if case SystemAccessError.permissionDenied = error {
                // Real denied attempt: honest read-only label.
                // Creation stays enabled (view), so a later
                // success can still replace this verdict.
                writeState = .readOnly
            } else if writeState == .verified
                    || writeState == .assumedWritable {
                // A collision (alreadyExists, incl. the race
                // where the name appeared after listing) or an
                // over-long name (ENAMETOOLONG, only the file
                // system knows the exact limit) is not write
                // evidence either.
                if Self.isNameOnlyCreateError(error) {
                    // keep verified
                } else {
                    writeState = .unverified
                }
            }
            await load()
            return SystemAccessErrorPresentation
                .present(error, target: locationAccess).alertText
        }
    }

    /// Creates a text file through the engine's staged write + exclusive
    /// create, refusing to overwrite an existing entry.
    func createTextFile(named rawName: String, content: String) async -> String? {
        // Name validation / collision are not write evidence:
        // a typo must not downgrade a verified write state.
        let name: String
        do {
            name = try PrivilegedDirectoryAccess.validateNewItemName(rawName)
            guard !entries.contains(where: { $0.name == name }) else {
                throw SystemAccessError.alreadyExists
            }
        } catch {
            if case SystemAccessError.alreadyExists = error {
                await load()
            }
            return SystemAccessErrorPresentation
                .present(error, target: locationAccess).alertText
        }
        do {
            let data = Data(content.utf8)
            let readBack = try await withLease { lease in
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
                // Verified only after write + readback of the
                // target itself matching. Readback error/mismatch
                // is unconfirmed, not success (Grok R2 Med6);
                // cancellation propagates, never try?-swallowed.
                // Other readback errors return false so withLease
                // does not retry the exclusive create.
                do {
                    // Capped readback (stage 29): the target was
                    // just created at data.count; an unbounded
                    // read of a swapped/grown file is not a
                    // verification, it is an allocation.
                    if let workspace = lease as? DirectoryWorkspace {
                        return try await workspace.readCapped(
                            name, maxBytes: data.count) == data
                    }
                    return try await lease.read(name) == data
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return false
                }
            }
            statusMessage = nil
            writeState = readBack ? .verified : .unverified
            await load()
            return readBack ? nil : NSLocalizedString(
                "files.create.readback_unconfirmed", comment: "")
        } catch {
            // Includes readback IO/cancellation errors after the
            // exclusive create landed: unconfirmed, label
            // downgraded, error surfaced — never nil success.
            if case SystemAccessError.permissionDenied = error {
                writeState = .readOnly
            } else if writeState == .verified
                    || writeState == .assumedWritable {
                // Collision / over-long name is not write
                // evidence (see above).
                if Self.isNameOnlyCreateError(error) {
                    // keep verified
                } else {
                    writeState = .unverified
                }
            }
            await load()
            return SystemAccessErrorPresentation
                .present(error, target: locationAccess).alertText
        }
    }

    /// Create failures that indict only the chosen name, never
    /// the directory's writability: a collision, or a name the
    /// file system rejects as too long.
    private static func isNameOnlyCreateError(_ error: any Error) -> Bool {
        switch error {
        case SystemAccessError.alreadyExists:
            return true
        case SystemAccessError.posix(let code):
            return code == ENAMETOOLONG
        default:
            return false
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
            // Re-acquiring: the stage label must not keep
            // claiming "listing" while a fresh grant is
            // being negotiated (only load() sets a stage).
            if loadStage != nil { loadStage = .acquiring }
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
        /// be wrong. Area strings are `PrivilegedProbeArea`
        /// localized display names; identity keys off the enum.
        /// `unverifiedAreas` were cancelled or timed out before a real
        /// verdict; they are neither granted nor denied.
        /// `reachableAreas` were granted by the daemon but listing the
        /// root failed (device 2026-12-26: Library and MobileGestalt
        /// grants landed while root listing was refused). Reachable is
        /// proven access, so it is never reported as denied; it is also
        /// not all-green, because browsing that root will not work.
        /// `previouslyVerifiedAreas` were not rechecked successfully
        /// this round (transient daemon failure) but carry bound read
        /// evidence from an earlier real listing (Wallet): neither
        /// this-round granted (never all-green) nor "not verified
        /// yet", which would misreport the earlier proof.
        case partial(
            grantedAreas: [String],
            reachableAreas: [String],
            deniedAreas: [String],
            unverifiedAreas: [String],
            previouslyVerifiedAreas: [String]
        )
        /// No area granted yet, but at least one probe never reached a
        /// verdict (cancelled / timed out), so "not granted" — and the
        /// reinstall prescription that comes with it — would be a guess.
        case unverified(
            deniedAreas: [String],
            unverifiedAreas: [String],
            previouslyVerifiedAreas: [String],
            message: String
        )
        case notGranted(message: String)
    }

    private(set) var state: State = .checking
    /// Determinate 5-area probe progress while checking.
    private(set) var progress: ProbeProgress?
    /// Last line of the bridge diagnostics log in Documents, when present.
    private(set) var lastLogLine: String?

    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    private let documentsRootURL: URL?
    /// Wallet evidence store; injectable so tests never read or
    /// clear the real defaults.
    private let evidenceDefaults: UserDefaults
    /// Injectable for tests; production shares one cache app-wide.
    var probeCache = PrivilegedProbeCache()

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        documentsRootURL: URL? = nil,
        evidenceDefaults: UserDefaults = .standard
    ) {
        self.access = access
        self.routes = routes
        self.documentsRootURL = documentsRootURL
        self.evidenceDefaults = evidenceDefaults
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
                progress = nil
                return
            }
            isChecking = true
            state = .checking
            progress = ProbeProgress(
                completed: 0,
                total: PrivilegedProbeArea.allCases.count,
                currentTitle: nil, waitingForTurn: true)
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
                progress = nil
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
            // Joiner: performCheck ran on the claiming
            // instance and cleared ITS progress; this
            // instance's waiting progress must clear too.
            progress = nil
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
        let probes: [(area: PrivilegedProbeArea, kind: ProbeKind)] = [
            (.springBoard, .location(
                .privateDirectory(rootPath: "/private/var/mobile/Library/SpringBoard"),
                path: "/private/var/mobile/Library/SpringBoard")),
            (.preferences, .location(
                .privateDirectory(rootPath: "/private/var/mobile/Library/Preferences"),
                path: "/private/var/mobile/Library/Preferences")),
            (.appGroups, .location(
                .privateDirectory(rootPath: "/private/var/mobile/Containers/Shared/AppGroup"),
                path: "/private/var/mobile/Containers/Shared/AppGroup")),
            (.walletPasses, .location(
                .passes(rootPath: "/private/var/mobile/Library/Passes/Cards"),
                path: "/private/var/mobile/Library/Passes/Cards")),
            (.appData, .location(
                .privateDirectory(rootPath: "/private/var/mobile/Containers/Data/Application"),
                path: "/private/var/mobile/Containers/Data/Application"))
        ]
        var granted: [PrivilegedProbeArea] = []
        var reachable: [PrivilegedProbeArea] = []
        var denied: [PrivilegedProbeArea] = []
        var unverified: [PrivilegedProbeArea] = []
        var previouslyVerified: [PrivilegedProbeArea] = []
        var transient: Set<PrivilegedProbeArea> = []
        var routeName: String?
        var firstFailure: String?
        // Med2: once an acquisition fails transiently (bridge
        // busy / VoiceShortcuts not answering, -2; timeout; daemon
        // load -6/-44), the daemon has just said it cannot answer:
        // probing the remaining areas this round only hammers it
        // and flip-flops verdicts. Remaining areas are unverified
        // without an acquisition. Hard refusals (EPERM etc.) and
        // sub-probe cancellation continue as before. A transient
        // list failure after a landed grant stops the round too
        // (Grok R2 Med4): list() uses the same bridge, so -2 /
        // timeout there is the same not-answering daemon.
        var transientStop = false
        var probeDone = 0
        progress = ProbeProgress(
            completed: 0, total: probes.count,
            currentTitle: nil, waitingForTurn: false)
        for probe in probes {
            if transientStop {
                transient.insert(probe.area)
                unverified.append(probe.area)
                probeDone += 1
                progress = ProbeProgress(
                    completed: probeDone, total: probes.count,
                    currentTitle: probe.area.displayName,
                    waitingForTurn: false)
                continue
            }
            progress = ProbeProgress(
                completed: probeDone, total: probes.count,
                currentTitle: probe.area.displayName,
                waitingForTurn: false)
            defer {
                probeDone += 1
                progress = ProbeProgress(
                    completed: probeDone, total: probes.count,
                    currentTitle: probe.area.displayName,
                    waitingForTurn: false)
            }
            do {
                let lease = try await acquire(probe.kind)
                do {
                    let entries = try await lease.list()
                    if routeName == nil { routeName = lease.route.displayName }
                    await lease.close()
                    granted.append(probe.area)
                    // Only a non-empty real Cards listing records
                    // read evidence; an empty root proves nothing
                    // about card access.
                    if probe.area == .walletPasses, !entries.isEmpty {
                        WalletAccessEvidence.recordReadVerified(
                            defaults: evidenceDefaults)
                    }
                } catch {
                    await lease.close()
                    // Grant landed, listing failed: reachable, not
                    // denied. Only cancellation / transient daemon
                    // load is no verdict at all.
                    if !Self.isListPermissionRefusal(error) {
                        // Cancellation/transient and every non-
                        // permission list error: no verdict, never
                        // a structural reachable pinned for 300s.
                        transient.insert(probe.area)
                        unverified.append(probe.area)
                        if Self.isTransient(error) {
                            transientStop = true
                        }
                    } else {
                        if routeName == nil {
                            routeName = lease.route.displayName
                        }
                        reachable.append(probe.area)
                    }
                    if firstFailure == nil {
                        firstFailure = SystemAccessErrorPresentation
                            .present(error).alertText
                    }
                }
            } catch is CancellationError {
                transient.insert(probe.area)
                // A cancelled sub-probe (timeout race loser, engine
                // cancellation check after a grant) is no verdict at
                // all: record this area unverified, never let it flip
                // granted areas or surface as the overall error.
                unverified.append(probe.area)
            } catch SystemAccessError.timedOut {
                // Acquire-stage timeout (list errors are handled
                // above): daemon not answering, stop the round.
                transient.insert(probe.area)
                unverified.append(probe.area)
                transientStop = true
                if firstFailure == nil {
                    firstFailure = SystemAccessErrorPresentation
                        .present(SystemAccessError.timedOut)
                        .alertText
                }
            } catch {
                if Self.isTransient(error) {
                    // Daemon-load failure is no verdict: unverified,
                    // never a hard denial / reinstall verdict, and
                    // no further acquisitions this round (Med2).
                    transient.insert(probe.area)
                    unverified.append(probe.area)
                    transientStop = true
                } else {
                    denied.append(probe.area)
                }
                if firstFailure == nil { firstFailure = SystemAccessErrorPresentation
                            .present(error).alertText }
            }
        }
        // A hard Wallet denial (grant refused, or grant landed
        // but listing refused on permission grounds) voids past
        // evidence: current refusal outranks past success, so a
        // later transient round cannot resurrect it.
        if denied.contains(.walletPasses)
            || reachable.contains(.walletPasses) {
            WalletAccessEvidence.clear(defaults: evidenceDefaults)
        }
        // Wallet read evidence outranks a transient probe failure
        // only as history (Med5): cards demonstrably loaded
        // before, so a daemon-not-answering (-2) round must not
        // demote Wallet to "not verified yet" — but Cards was not
        // listed this round, so it must not join this round's
        // granted areas or make the banner all-green either. It
        // lands in previouslyVerified: last read verified, not
        // rechecked this round. A hard denial is never
        // overridden (and cleared the evidence above). Write
        // remains separately labeled unverified in the banner
        // until a real replacement receipt proves it. The area
        // stays in `transient` so this not-rechecked verdict
        // caches briefly, never for the full TTL.
        if unverified.contains(.walletPasses),
           WalletAccessEvidence.readVerified(defaults: evidenceDefaults) {
            unverified.removeAll { $0 == .walletPasses }
            if !previouslyVerified.contains(.walletPasses) {
                previouslyVerified.append(.walletPasses)
            }
        }
        state = Self.aggregate(
            granted: granted.map(\.displayName),
            reachable: reachable.map(\.displayName),
            denied: denied.map(\.displayName),
            unverified: unverified.map(\.displayName),
            previouslyVerified: previouslyVerified.map(\.displayName),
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
        progress = nil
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
    /// -6 (daemon timeout), -10 (backoff) and -44 (MG race lost). Descriptor
    /// exhaustion (EMFILE/ENFILE) is the local form of the same
    /// no-verdict shape: the grant was never really tested, and
    /// acquiring the remaining areas only fails the same way, so
    /// it stops the round instead of reading as a hard denial.
    /// Daemon-not-answering subset of transient (timeout,
    /// load codes -2/-6/-44), excluding descriptor
    /// exhaustion: after a landed grant, cache-served
    /// same-ancestor children need no daemon answer, but
    /// they do need descriptors.
    nonisolated static func isDaemonNotAnswering(
        _ error: any Error
    ) -> Bool {
        switch error {
        case SystemAccessError.timedOut:
            return true
        case SystemAccessError.acquisitionFailed(
            let route, let code, _):
            // worse_query -2/-6 are a missing library / NULL
            // token, not a daemon stall (gate stage 4, same
            // dispatch as the presentation layer). The MG
            // range (-44) can still arrive on this route via
            // the MobileGestalt path and stays transient.
            if route == .worseQuery, code > -21 { return false }
            return [-2, -6, -10, -44].contains(code)
        default:
            return false
        }
    }

    nonisolated static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case SystemAccessError.timedOut:
            return true
        case SystemAccessError.acquisitionFailed(
            let route, let code, _):
            // Same set the presentation layer calls transient
            // (agy 0.3.9): daemon-load codes plus consume /
            // token-mismatch codes (-8 hotd0g, -24/-25
            // SystemGroup, -46 MG), where a fresh token can
            // succeed and hammering the remaining areas with
            // the same broken token shape helps nobody.
            // backendUnavailable is scope, never transient.
            // Route-aware (gate stage 4): worse_query reuses
            // -2/-6 for library/token failures the
            // presentation layer calls hard scope; stopping
            // the round as "daemon busy" over them both
            // skipped remaining areas and disagreed with
            // the message shown for the same failure.
            if route == .worseQuery, code > -21 { return false }
            return [-2, -6, -8, -10, -24, -25, -44, -46]
                .contains(code)
        case SystemAccessError.posix(let code):
            return code == EMFILE || code == ENFILE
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
        previouslyVerified: [String] = [],
        routeName: String,
        firstFailure: String
    ) -> State {
        // All-green only when every area granted AND listed this
        // round; a reachable-but-not-listable area, or one only
        // previously verified and not rechecked this round
        // (Med5), keeps the banner partial.
        if !granted.isEmpty && denied.isEmpty && unverified.isEmpty
            && reachable.isEmpty && previouslyVerified.isEmpty {
            return .granted(routeName: routeName)
        }
        // Partial needs fresh proven access (granted or reachable)
        // in this round; stale grants never resurrect a verdict.
        if !granted.isEmpty || !reachable.isEmpty {
            return .partial(
                grantedAreas: granted,
                reachableAreas: reachable,
                deniedAreas: denied,
                unverifiedAreas: unverified,
                previouslyVerifiedAreas: previouslyVerified
            )
        }
        if !unverified.isEmpty || !previouslyVerified.isEmpty {
            return .unverified(
                deniedAreas: denied,
                unverifiedAreas: unverified,
                previouslyVerifiedAreas: previouslyVerified,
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
        // Stage 30: a failed seek must not fall back to reading
        // the whole unbounded log, and the read itself is capped
        // at the tail size — the file can grow between the seek
        // and the read. Lossy decoding: the tail can start
        // mid-scalar, which must not hide the last line.
        guard let size = try? handle.seekToEnd() else { return nil }
        let tail: UInt64 = 8192
        guard (try? handle.seek(
            toOffset: size > tail ? size - tail : 0)) != nil,
              let data = try? handle.read(upToCount: Int(tail))
        else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").last.map(String.init)
    }
}
