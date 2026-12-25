// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Narrow media authorization provider used by XCTest and offline fixtures.
///
/// It hands out roots the caller already owns and never claims to be a real
/// iOS system root. Production wiring connects a SystemAccess backend instead.
public struct DirectoryMediaRootProvider: MediaRootProviding {
    public struct Roots: Sendable {
        public var appContainers: [String: URL]
        public var appNames: [String: String]
        public var appGroups: [String: [String: URL]]
        public var callToneRoot: URL?
        public var passcodeLibraryRoot: URL?
        public var phoneContainerRoot: URL?

        public init(
            appContainers: [String: URL] = [:],
            appNames: [String: String] = [:],
            appGroups: [String: [String: URL]] = [:],
            callToneRoot: URL? = nil,
            passcodeLibraryRoot: URL? = nil,
            phoneContainerRoot: URL? = nil
        ) {
            self.appContainers = appContainers
            self.appNames = appNames
            self.appGroups = appGroups
            self.callToneRoot = callToneRoot
            self.passcodeLibraryRoot = passcodeLibraryRoot
            self.phoneContainerRoot = phoneContainerRoot
        }
    }

    private let roots: Roots

    public init(roots: Roots) {
        self.roots = roots
    }

    public func prepare() async throws {}

    public func installedApps() -> [MediaTargetApp] {
        roots.appContainers.keys.sorted().map { id in
            MediaTargetApp(id: id, name: roots.appNames[id] ?? id)
        }
    }

    public func appContainerRoot(for app: MediaTargetApp) throws -> MediaAuthorizedRoot {
        guard let url = roots.appContainers[app.id] else {
            throw MediaAccessError.unknownApplication(app.id)
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: app.id, label: app.name)
    }

    public func appGroupIdentifiers(for app: MediaTargetApp) -> [String] {
        (roots.appGroups[app.id] ?? [:]).keys.sorted()
    }

    public func appGroupRoot(for app: MediaTargetApp, group: String) throws -> MediaAuthorizedRoot {
        guard let url = roots.appGroups[app.id]?[group] else {
            throw MediaAccessError.unknownApplication("\(app.id)/\(group)")
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: group, label: group)
    }

    public func callToneRoot() throws -> MediaAuthorizedRoot {
        guard let url = roots.callToneRoot else {
            throw MediaAccessError.authorizationUnavailable
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: "call-tones")
    }

    public func passcodeLibraryRoot() throws -> MediaAuthorizedRoot {
        guard let url = roots.passcodeLibraryRoot else {
            throw MediaAccessError.authorizationUnavailable
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: "system-library")
    }

    public func phoneContainerRoot() throws -> MediaAuthorizedRoot {
        guard let url = roots.phoneContainerRoot else {
            throw MediaAccessError.authorizationUnavailable
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: DialerKeypadEngine.phoneBundleIdentifier)
    }
}
