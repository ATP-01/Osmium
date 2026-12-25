import Foundation

/// Explicit, revocable grant describing where installed app containers live and how they may be enumerated.
///
/// This is the single injection boundary between Osmium's UI and the private app-container filesystem.
/// A grant is only ever produced by an ``AppRootAccessProvider``; nothing in the app may synthesize one
/// from a plain existence check (``DirectPosixContainerAccess`` is a filesystem helper, not an authorization).
public struct AppAuthorizedRootGrant: Sendable {
    public let roots: AppContainerRoots
    public let access: any AppContainerAccessProtocol
    public let crashLogPaths: [String]
    public let protectedSystemPrefixes: Set<String>

    public init(
        roots: AppContainerRoots,
        access: any AppContainerAccessProtocol,
        crashLogPaths: [String] = [],
        protectedSystemPrefixes: Set<String> = []
    ) {
        self.roots = roots
        self.access = access
        self.crashLogPaths = crashLogPaths
        self.protectedSystemPrefixes = protectedSystemPrefixes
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
