import Foundation

/// Explicit, revocable grant describing where installed app containers live and how they may be enumerated.
///
/// This is the single injection boundary between Osmium's UI and the private app-container filesystem.
/// A grant is only ever produced by an ``AppRootAccessProvider``; nothing in the app may synthesize one
/// from a plain existence check (``DirectPosixContainerAccess`` is a filesystem helper, not an authorization).
/// Crash-report location cleaned by the Cleaner when the user opts in. No
/// other crash-log path constant existed in the codebase; this is the
/// standard iOS CrashReporter directory under the mobile Library.
public enum AppCrashLogLocation {
    public static let directoryPath = "/private/var/mobile/Library/Logs/CrashReporter"
    /// Ancestor granted when iOS refuses the leaf directory (same upstream
    /// pattern as the SpringBoard/WebClips Library grant).
    public static let libraryRootPath = "/private/var/mobile/Library"
    /// System areas a cache clean must never touch. Deliberately excludes
    /// `Library/Logs` and its ancestors: protected prefixes feed the
    /// scanner's exclusion policy, so listing an ancestor of the crash-log
    /// directory would exclude the crash logs themselves.
    public static let protectedSystemPrefixes: Set<String> = [
        "/System",
        "/private/var/db",
        "/private/var/mobile/Library/Preferences",
        "/private/var/mobile/Library/FrontBoard",
        "/private/var/mobile/Library/SpringBoard"
    ]
}

/// Per-root outcome of an app-root acquisition. Roots are independent:
/// one refused root must not hide the others, and a denied root must be
/// visible where its absence would otherwise look like an empty catalog.
public struct AppRootAccessState: Sendable, Equatable, Hashable {
    public let name: String
    public let path: String
    public let granted: Bool
    public let reason: String?

    public init(name: String, path: String, granted: Bool, reason: String? = nil) {
        self.name = name
        self.path = path
        self.granted = granted
        self.reason = reason
    }
}

public struct AppAuthorizedRootGrant: Sendable {
    public let roots: AppContainerRoots
    public let access: any AppContainerAccessProtocol
    public let crashLogPaths: [String]
    public let protectedSystemPrefixes: Set<String>
    /// Why crash-log access could not be granted, when `crashLogPaths` is
    /// empty because acquisition failed. Surfaced in the Cleaner instead of
    /// letting the toggle silently do nothing.
    public let crashLogUnavailableReason: String?
    /// Granted/denied outcome per root, in acquisition order.
    public let rootStates: [AppRootAccessState]

    public var deniedRoots: [AppRootAccessState] { rootStates.filter { !$0.granted } }

    /// Held fd leases for the roots engines must walk descriptor-
    /// by-descriptor. Plain-path enumeration under a consumed
    /// extension scanned 0 containers on device (0.3.5) while the
    /// fd-based probe listed App Data fine, so scan/clean code
    /// uses these leases, never plain paths. Set by the provider
    /// before the grant is handed out; released with the grant.
    var appDataLease: (any AccessLease)?
    /// Held App Groups root lease, when the provider acquired one.
    /// Engines that never walk App Groups must not cause this root
    /// to be acquired at all (a refused unused root pollutes the
    /// denied-root notes and burns a daemon acquisition); when it
    /// is acquired, the lease is exposed here instead of being
    /// held invisibly by the provider.
    var appGroupLease: (any AccessLease)?
    var crashLogLease: (any AccessLease)?
    /// Lease on the CrashReporter directory itself, when the
    /// provider verified the leaf. Preferred over `crashLogLease`
    /// (which may be the Library ancestor): leaf-vs-ancestor is
    /// then known from which field is set, never guessed by
    /// comparing path strings.
    var crashLogLeafLease: (any AccessLease)?

    public init(
        roots: AppContainerRoots,
        access: any AppContainerAccessProtocol,
        crashLogPaths: [String] = [],
        protectedSystemPrefixes: Set<String> = [],
        crashLogUnavailableReason: String? = nil,
        rootStates: [AppRootAccessState] = []
    ) {
        self.roots = roots
        self.access = access
        self.crashLogPaths = crashLogPaths
        self.protectedSystemPrefixes = protectedSystemPrefixes
        self.crashLogUnavailableReason = crashLogUnavailableReason
        self.rootStates = rootStates
    }
}

/// Narrow optional provider that supplies the real ``AppContainerRoots`` and ``AppContainerAccessProtocol``
/// behavior required by the app management engines.
///
/// `nil` must be surfaced honestly as "authorization required" and must disable
/// every operation that reads or mutates private app containers.
public protocol AppRootAccessProvider: Sendable {
    func acquireAppRoots() async throws -> AppAuthorizedRootGrant
    func releaseAppRoots(_ grant: AppAuthorizedRootGrant) async
}

public extension AppRootAccessProvider {
    func releaseAppRoots(_ grant: AppAuthorizedRootGrant) async {}
}

public enum AppRootAccessError: Error, Sendable, Equatable, LocalizedError {
    case authorizationRequired
    case denied(String)

    public var errorDescription: String? {
        switch self {
        case .authorizationRequired:
            return NSLocalizedString("error.app_root.authorization_required", comment: "")
        case .denied(let detail):
            return String(format: NSLocalizedString("error.app_root.denied", comment: ""), detail)
        }
    }
}
