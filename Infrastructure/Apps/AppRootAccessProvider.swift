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

public struct AppAuthorizedRootGrant: Sendable {
    public let roots: AppContainerRoots
    public let access: any AppContainerAccessProtocol
    public let crashLogPaths: [String]
    public let protectedSystemPrefixes: Set<String>
    /// Why crash-log access could not be granted, when `crashLogPaths` is
    /// empty because acquisition failed. Surfaced in the Cleaner instead of
    /// letting the toggle silently do nothing.
    public let crashLogUnavailableReason: String?

    public init(
        roots: AppContainerRoots,
        access: any AppContainerAccessProtocol,
        crashLogPaths: [String] = [],
        protectedSystemPrefixes: Set<String> = [],
        crashLogUnavailableReason: String? = nil
    ) {
        self.roots = roots
        self.access = access
        self.crashLogPaths = crashLogPaths
        self.protectedSystemPrefixes = protectedSystemPrefixes
        self.crashLogUnavailableReason = crashLogUnavailableReason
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
