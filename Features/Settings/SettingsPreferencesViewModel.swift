import Foundation
import Observation

/// Stores the app-preference keys that must stay consistent with `@AppStorage` readers.
public enum SettingsPreferenceKeys {
    public static let appearance = "osmium.appearance"
}

/// Async storage seam so tests can inject temporary real stores or controlled failures/gates.
public protocol SettingsPreferenceStoreProtocol: Sendable {
    func string(forKey key: String) async -> String?
    func bool(forKey key: String) async -> Bool?
    func set(_ value: String, forKey key: String) async
    func set(_ value: Bool, forKey key: String) async
}

/// `UserDefaults` is documented as thread-safe for reads and writes but is not annotated
/// `Sendable` in the SDK, so this adapter vouches for it explicitly.
public struct UserDefaultsSettingsPreferenceStore: SettingsPreferenceStoreProtocol, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func string(forKey key: String) async -> String? {
        defaults.string(forKey: key)
    }

    public func bool(forKey key: String) async -> Bool? {
        guard defaults.object(forKey: key) != nil else { return nil }
        return defaults.bool(forKey: key)
    }

    public func set(_ value: String, forKey key: String) async {
        defaults.set(value, forKey: key)
    }

    public func set(_ value: Bool, forKey key: String) async {
        defaults.set(value, forKey: key)
    }
}

/// Page-local draft state for the existing Settings app preferences.
///
/// Appearance stays page-local until `apply()` writes it and
/// then rereads the stored value. File defaults are hardcoded
/// (0.3.10) and no longer stored preferences.
@MainActor
@Observable
public final class SettingsPreferencesViewModel {
    public struct Stored: Sendable, Hashable {
        public var appearance: AppAppearance

        public init(appearance: AppAppearance = .system) {
            self.appearance = appearance
        }
    }

    private let store: any SettingsPreferenceStoreProtocol

    public private(set) var stored: Stored
    public var draft: Stored

    public private(set) var isApplying = false
    public private(set) var applyError: String?
    public private(set) var didVerifyLastApply = false
    private var hasStartedLoading = false

    public init(store: any SettingsPreferenceStoreProtocol = UserDefaultsSettingsPreferenceStore()) {
        self.store = store
        self.stored = Stored()
        self.draft = Stored()
    }

    public var hasModifiedDraft: Bool {
        draft != stored
    }

    public var canApply: Bool {
        hasModifiedDraft && !isApplying
    }

    public func reloadIfNeeded() async {
        guard !hasStartedLoading else { return }
        hasStartedLoading = true
        await reload()
    }

    /// Rereads storage without overwriting an edit made while the asynchronous read was in flight.
    public func reload() async {
        let loaded = await Self.read(from: store)
        let shouldRestoreDraft = draft == stored
        stored = loaded
        if shouldRestoreDraft {
            draft = loaded
        }
        applyError = nil
        didVerifyLastApply = false
    }

    public func discardDraft() {
        guard !isApplying else { return }
        draft = stored
        applyError = nil
        didVerifyLastApply = false
    }

    public func apply() async {
        guard canApply else { return }
        isApplying = true
        applyError = nil
        didVerifyLastApply = false
        defer { isApplying = false }

        let target = draft
        await store.set(target.appearance.rawValue, forKey: SettingsPreferenceKeys.appearance)

        // Reread before reporting success.
        let reread = await Self.read(from: store)
        guard reread == target else {
            // Keep the user's modification so it can be retried or discarded.
            stored = reread
            applyError = SettingsTransferVerificationError.preferencesMismatch.localizedDescription
            return
        }
        stored = reread
        draft = reread
        didVerifyLastApply = true
    }

    private static func read(from store: any SettingsPreferenceStoreProtocol) async -> Stored {
        Stored(
            appearance: AppAppearance(
                rawValue: await store.string(forKey: SettingsPreferenceKeys.appearance) ?? ""
            ) ?? .system
        )
    }
}
