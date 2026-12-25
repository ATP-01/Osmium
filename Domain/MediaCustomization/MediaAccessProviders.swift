// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Narrow authorization boundary between Osmium's media engines and a real
/// SystemAccess backend.
///
/// Nothing in this file invents a substitute for private app or system roots.
/// An implementation either hands back a genuinely authorized root or throws,
/// so the UI can report "authorization unavailable" instead of writing to an
/// ordinary Documents directory.
public enum MediaAccessError: Error, LocalizedError, Sendable, Equatable {
    case authorizationUnavailable
    case notPrepared
    case providerRejected(String)
    case unknownApplication(String)

    public var errorDescription: String? {
        switch self {
        case .authorizationUnavailable:
            return NSLocalizedString("media.error.authorization_unavailable", comment: "")
        case .notPrepared:
            return NSLocalizedString("media.error.not_prepared", comment: "")
        case .providerRejected(let detail):
            return detail
        case .unknownApplication(let identifier):
            return String(
                format: NSLocalizedString("media.error.unknown_application", comment: ""),
                identifier
            )
        }
    }
}

/// Supplies authorized roots for every private media target.
///
/// The engine closures (`containerResolver`, `groupResolver`, `groupInventory`)
/// are synchronous, so accessors are synchronous too. Implementations acquire or
/// refresh their leases inside `prepare()` and must throw when authorization is
/// unavailable rather than falling back to a readable sandbox directory.
public protocol MediaRootProviding: Sendable {
    /// Acquires or refreshes authorized leases. Called before any accessor.
    func prepare() async throws

    /// Applications whose data containers may be scanned for sounds and launch artwork.
    func installedApps() -> [MediaTargetApp]

    /// Data container root of `app` (contains `Library/Sounds`, `Library/SplashBoard`).
    func appContainerRoot(for app: MediaTargetApp) throws -> MediaAuthorizedRoot

    /// App group identifiers owned by `app`; may be empty.
    func appGroupIdentifiers(for app: MediaTargetApp) -> [String]

    /// Shared app group container root for `app` and `group`.
    func appGroupRoot(for app: MediaTargetApp, group: String) throws -> MediaAuthorizedRoot

    /// `Library/CallServices/Greetings/default` for call disclosure tones.
    func callToneRoot() throws -> MediaAuthorizedRoot

    /// System `Library` root containing `Caches/TelephonyUI-8|9|10` for the passcode keypad.
    func passcodeLibraryRoot() throws -> MediaAuthorizedRoot

    /// `com.apple.mobilephone` data container root for the dialer keypad.
    func phoneContainerRoot() throws -> MediaAuthorizedRoot
}

/// Live `com.apple.syslog_relay` line source for notification sound capture.
public protocol NotificationCaptureProviding: Sendable {
    /// Non-nil when live capture cannot start. The UI must show this reason
    /// instead of pretending that a capture session is running.
    var unavailableReason: String? { get }

    /// Streams raw log lines until the consumer stops iterating.
    func liveLines() async throws -> AsyncStream<String>
}
