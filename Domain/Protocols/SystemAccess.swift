import Foundation

enum AccessTarget: Sendable {
    case appGroup(String)
    case selectedDirectory(URL)
    case systemGroup(String)
    case privateDirectory(String)
    case passes
}

enum AccessRoute: String, Sendable {
    case auto, appGroup, selectedDirectory, hotd0g
    case worseQuery = "worse_query"
    case containerManager = "container_manager"
}

extension AccessRoute {
    /// Label used by diagnostics and by the user-facing error surface.
    var displayName: String {
        switch self {
        case .auto: "Auto"
        case .appGroup: "App Group"
        case .selectedDirectory: "Selected Directory"
        case .hotd0g: "hotd0g"
        case .worseQuery: "worse_query"
        case .containerManager: "container_manager"
        }
    }
}

enum AccessAction: CaseIterable, Sendable, Hashable {
    case list, read, write, replace, delete
}

enum AccessCapability: Sendable, Equatable {
    case unknown, verified, denied
}

enum SystemAccessError: Error, Equatable, Sendable {
    case backendUnavailable(AccessRoute)
    case acquisitionFailed(route: AccessRoute, code: Int, reason: String)
    case groupUnavailable
    case permissionDenied
    case invalidPath
    case expired
    case closed
    case timedOut
    case missing
    case alreadyExists
    case noSpace
    case posix(Int32)
}

extension SystemAccessError: LocalizedError {
    /// Readable surface for UI. Route, numeric code and the underlying reason are
    /// preserved verbatim so a failed acquisition can be diagnosed without a log.
    var errorDescription: String? {
        switch self {
        case .backendUnavailable(let route):
            return "\(route.displayName) cannot reach this target."
        case .acquisitionFailed(let route, let code, let reason):
            return "\(route.displayName) could not acquire the target (code \(code)): \(reason)"
        case .groupUnavailable:
            return "The App Group container is unavailable."
        case .permissionDenied:
            return "The system denied access to this path."
        case .invalidPath:
            return "The path is not a valid System Access target."
        case .expired:
            return "The access lease expired."
        case .closed:
            return "The access lease is already closed."
        case .timedOut:
            return "The system did not answer in time."
        case .missing:
            return "The requested item does not exist."
        case .alreadyExists:
            return "An item with this name already exists."
        case .noSpace:
            return "The volume is out of space."
        case .posix(let code):
            let reason = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
            return "File operation failed: \(reason) (\(code))."
        }
    }
}

struct AccessEntry: Sendable {
    let file: WorkspaceFileEntry
    let isDirectory: Bool
}

protocol AccessLease: WorkspaceFileSystemProtocol {
    var route: AccessRoute { get }
    /// True once the lease expired or was closed; holders must re-acquire
    /// instead of reusing a dead lease forever.
    var isEnded: Bool { get async }
    /// Moves a staged file onto a target that must not already exist.
    /// Throws `.alreadyExists` instead of overwriting a file that appeared
    /// after the caller checked.
    func atomicCreateExclusive(stagedRelativePath: String, targetRelativePath: String) async throws
    var capabilities: [AccessAction: AccessCapability] { get async }
    func list() async throws -> [AccessEntry]
    func read(_ name: String) async throws -> Data
    func createDirectory(name: String) async throws
    /// Child lease under this lease's grant (descriptor walk, no new
    /// daemon acquisition). Scan code must use this instead of
    /// acquiring every subdirectory from the daemon.
    func childLease(directory: [String]) async throws -> any AccessLease
    func close() async
}

protocol SystemAccess: Sendable {
    func acquire(_ target: AccessTarget, directory: [String], actions: Set<AccessAction>,
                 route: AccessRoute, timeout: Duration, lifetime: Duration) async throws -> any AccessLease
    func release(_ lease: any AccessLease) async
}
