// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Holds the optional media authorization providers for the whole app.
///
/// Engines are built once with closures that read through this registry, so a
/// SystemAccess backend can be connected later without
/// rebuilding any engine or changing engine transaction behaviour.
public final class MediaAccessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var rootProvider: (any MediaRootProviding)?
    private var captureProvider: (any NotificationCaptureProviding)?
    private var rootsPrepared = false

    public init(
        root: (any MediaRootProviding)? = nil,
        capture: (any NotificationCaptureProviding)? = nil
    ) {
        self.rootProvider = root
        self.captureProvider = capture
    }

    // MARK: - Installation

    public func install(root provider: (any MediaRootProviding)?) {
        lock.lock()
        rootProvider = provider
        rootsPrepared = false
        lock.unlock()
    }

    public func install(capture provider: (any NotificationCaptureProviding)?) {
        lock.lock()
        captureProvider = provider
        lock.unlock()
    }

    // MARK: - Access

    public var root: (any MediaRootProviding)? {
        lock.lock()
        defer { lock.unlock() }
        return rootProvider
    }

    public var capture: (any NotificationCaptureProviding)? {
        lock.lock()
        defer { lock.unlock() }
        return captureProvider
    }

    public var isRootConnected: Bool { root != nil }
    public var isCaptureConnected: Bool { capture != nil }

    /// Acquires authorized leases. Must succeed before any accessor is used.
    public func prepareRoots() async throws {
        guard let provider = root else {
            throw MediaAccessError.authorizationUnavailable
        }
        try await provider.prepare()
        markRootsPrepared()
    }

    private func markRootsPrepared() {
        lock.lock()
        rootsPrepared = true
        lock.unlock()
    }

    public func invalidatePreparedRoots() {
        lock.lock()
        rootsPrepared = false
        lock.unlock()
    }

    /// Engine-side accessor. Throws instead of substituting a readable sandbox root.
    public func requireRoot() throws -> any MediaRootProviding {
        lock.lock()
        let provider = rootProvider
        let prepared = rootsPrepared
        lock.unlock()

        guard let provider else {
            throw MediaAccessError.authorizationUnavailable
        }
        guard prepared else {
            throw MediaAccessError.notPrepared
        }
        return provider
    }

    public var captureUnavailableReason: String? {
        guard let provider = capture else {
            return NSLocalizedString("media.capture.provider_missing", comment: "")
        }
        return provider.unavailableReason
    }
}
