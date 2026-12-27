import Darwin
import Foundation

/// Persisted proof of what Wallet access has actually been exercised.
///
/// Read success does not prove write permission (Yuhao, 2026-12-27):
/// cards loading verifies read only. Write is verified only after a
/// real card-art replacement/restore whose receipt carries written
/// files from the real device Passes root (the store rereads and
/// verifies before issuing that receipt). The Home banner reads this
/// evidence so a transient daemon failure (-2, VoiceShortcuts not
/// answering) does not demote a Wallet that demonstrably loaded, and
/// so it can label write honestly as unverified until then.
///
/// Evidence is bound to the environment that earned it (OS version +
/// OS build + app version/build + bundle ID): an OS update, a new
/// Osmium build, or a reinstall under a different bundle ID must
/// re-earn it instead of inheriting a stale verdict forever. Read
/// and write carry separate bindings so re-earning read after an
/// update cannot resurrect a write verdict from before it. A hard
/// denial clears both: current refusal outranks past success.
/// Unbound legacy timestamps (pre-binding builds) are not trusted.
enum WalletAccessEvidence {
    /// Exposed so the banner can observe them with `@AppStorage`
    /// and refresh when evidence is recorded/cleared while visible.
    static let readVerifiedAtKey = "osmium.wallet.readVerifiedAt"
    static let writeVerifiedAtKey = "osmium.wallet.writeVerifiedAt"
    static let readEnvironmentKey = "osmium.wallet.readVerifiedEnvironment"
    static let writeEnvironmentKey = "osmium.wallet.writeVerifiedEnvironment"

    /// Fingerprint of the environment evidence is bound to.
    static var currentEnvironment: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let info = Bundle.main.infoDictionary
        let appVersion = info?["CFBundleShortVersionString"] as? String ?? "?"
        let appBuild = info?["CFBundleVersion"] as? String ?? "?"
        return [
            "os=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "osBuild=\(osBuild)",
            "app=\(appVersion)+\(appBuild)",
            "bundle=\(Bundle.main.bundleIdentifier ?? "?")"
        ].joined(separator: "|")
    }

    private static var osBuild: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0,
              size > 1
        else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        // withUnsafeMutableBytes: &buffer is [CChar] inout, whose
        // conversion to UnsafeMutableRawPointer is not guaranteed
        // under Swift 6; the raw buffer pointer is exact.
        let rc = buffer.withUnsafeMutableBytes { raw in
            sysctlbyname(
                "kern.osversion", raw.baseAddress, &size, nil, 0)
        }
        // Same bounds/NUL proof as the Gestalt sysctl reader:
        // never hand String(cString:) a buffer whose terminator
        // was not verified inside the allocation.
        guard rc == 0, size > 1, size <= buffer.count,
              buffer[size - 1] == 0
        else { return "?" }
        return String(cString: buffer)
    }

    static func recordReadVerified(
        defaults: UserDefaults = .standard, at date: Date = Date(),
        environment: String = currentEnvironment
    ) {
        defaults.set(date.timeIntervalSince1970, forKey: readVerifiedAtKey)
        defaults.set(environment, forKey: readEnvironmentKey)
    }

    static func recordWriteVerified(
        defaults: UserDefaults = .standard, at date: Date = Date(),
        environment: String = currentEnvironment
    ) {
        // A verified write also proves read (receipt is readback-based).
        defaults.set(date.timeIntervalSince1970, forKey: writeVerifiedAtKey)
        defaults.set(environment, forKey: writeEnvironmentKey)
        defaults.set(date.timeIntervalSince1970, forKey: readVerifiedAtKey)
        defaults.set(environment, forKey: readEnvironmentKey)
    }

    /// A hard denial (grant refused, or grant landed but listing
    /// refused on permission grounds) voids past evidence.
    static func clear(defaults: UserDefaults = .standard) {
        for key in [readVerifiedAtKey, writeVerifiedAtKey,
                    readEnvironmentKey, writeEnvironmentKey] {
            defaults.removeObject(forKey: key)
        }
    }

    static func readVerified(
        defaults: UserDefaults = .standard,
        environment: String = currentEnvironment
    ) -> Bool {
        isVerified(
            at: defaults.double(forKey: readVerifiedAtKey),
            boundEnvironment: defaults.string(forKey: readEnvironmentKey),
            environment: environment)
    }

    static func writeVerified(
        defaults: UserDefaults = .standard,
        environment: String = currentEnvironment
    ) -> Bool {
        isVerified(
            at: defaults.double(forKey: writeVerifiedAtKey),
            boundEnvironment: defaults.string(forKey: writeEnvironmentKey),
            environment: environment)
    }

    /// Pure check shared with the banner's `@AppStorage` mirror.
    static func isVerified(
        at timestamp: Double, boundEnvironment: String?,
        environment: String = currentEnvironment,
        now: Date = Date()
    ) -> Bool {
        // Stage 43: a future timestamp (clock skew, tampered
        // defaults) is not evidence yet; small skew is fine.
        timestamp > 0
            && timestamp <= now.timeIntervalSince1970 + 300
            && boundEnvironment == environment
    }
}
