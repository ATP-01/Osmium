// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (PlistStore.swift, SpringBoard.swift).
import CoreFoundation
import Darwin
import Foundation

public struct DarwinActivationTransport: ActivationTransportProtocol {
    private typealias CFPreferencesFlushFn = @convention(c) (CFString, CFString) -> Void

    private static let cfPrefsFlushFn: CFPreferencesFlushFn? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "_CFPreferencesFlushCachesForIdentifier") else {
            return nil
        }
        return unsafeBitCast(sym, to: CFPreferencesFlushFn.self)
    }()

    public init() {}

    public func flushPreferencesCache(domainIdentifier: String, isGlobalAnyApplication: Bool) {
        guard let flush = Self.cfPrefsFlushFn else { return }
        if isGlobalAnyApplication {
            flush(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser)
        } else {
            flush(domainIdentifier as CFString, kCFPreferencesCurrentUser)
        }
    }

    public func postDarwinNotification(name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    public func probeGlobalPreference(key: String) {
        _ = CFPreferencesCopyValue(
            key as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }
}

public final class ActivationService: ActivationServiceProtocol {
    public let refreshPolicy: SpringBoardRefreshPolicy
    private let transport: any ActivationTransportProtocol

    public init(
        transport: any ActivationTransportProtocol = DarwinActivationTransport(),
        refreshPolicy: SpringBoardRefreshPolicy = .standard
    ) {
        self.transport = transport
        self.refreshPolicy = refreshPolicy
    }

    public func flushBeforeRead(domain: PreferenceDomain) {
        transport.flushPreferencesCache(
            domainIdentifier: domain.rawValue,
            isGlobalAnyApplication: domain == .globalPreferences
        )
    }

    public func activateAfterWrite(
        domains: Set<PreferenceDomain>,
        changedGlobalProbeKey: String? = nil
    ) -> ActivationReport {
        var flushed: [String] = []
        var notifications: [String] = []
        var seenNotifications = Set<String>()
        var probedKey: String? = nil

        let orderedDomains = PreferenceDomain.allCases.filter { domains.contains($0) }
        for domain in orderedDomains {
            transport.flushPreferencesCache(
                domainIdentifier: domain.rawValue,
                isGlobalAnyApplication: domain == .globalPreferences
            )
            flushed.append(domain.rawValue)

            if domain == .globalPreferences, let key = changedGlobalProbeKey {
                transport.probeGlobalPreference(key: key)
                probedKey = key
            }

            for name in domain.darwinNotifications where seenNotifications.insert(name).inserted {
                transport.postDarwinNotification(name: name)
                notifications.append(name)
            }
        }

        // Writing .GlobalPreferences requires flushing SpringBoard's cfprefsd cache as well.
        if domains.contains(.globalPreferences), !domains.contains(.springboard) {
            transport.flushPreferencesCache(
                domainIdentifier: PreferenceDomain.springboard.rawValue,
                isGlobalAnyApplication: false
            )
            flushed.append(PreferenceDomain.springboard.rawValue)
        }

        return ActivationReport(
            requirement: requirement(for: domains),
            flushedDomains: flushed,
            postedNotifications: notifications,
            probedGlobalKey: probedKey
        )
    }

    public func requirement(for domains: Set<PreferenceDomain>) -> ActivationRequirement {
        let requirements = Set(domains.map(\.activation))
        if requirements.contains(.respring) {
            return .respring
        }
        if requirements == [.relaunchApp("Camera")] {
            return .relaunchApp("Camera")
        }
        if requirements == [.relaunchApp("Safari")] {
            return .relaunchApp("Safari")
        }
        if requirements.contains(.rebootDaemon) {
            return .rebootDaemon
        }
        if let relaunch = requirements.first(where: {
            if case .relaunchApp = $0 { return true }
            return false
        }) {
            return relaunch
        }
        return .immediate
    }

    public func validateRespringAllowed(after requirement: ActivationRequirement) throws {
        guard requirement.allowsRespring else {
            throw SystemTweaksError.respringForbidden(
                "Restart the device directly without refreshing SpringBoard to prevent systemstatusd from rewriting cached overrides."
            )
        }
    }
}
