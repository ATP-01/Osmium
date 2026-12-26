// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

// MARK: - Launch Artwork Drafts

public enum LaunchArtworkDraftAction: String, Sendable, Hashable, Codable {
    case none
    case apply
    case restore
}

public struct LaunchArtworkDraft: Sendable, Hashable {
    public var action: LaunchArtworkDraftAction
    public var imported: MediaImportedFile?

    public init(action: LaunchArtworkDraftAction = .none, imported: MediaImportedFile? = nil) {
        self.action = action
        self.imported = imported
    }

    public var hasPendingWork: Bool {
        switch action {
        case .none: return false
        case .apply: return imported != nil
        case .restore: return true
        }
    }

    public mutating func reset() {
        action = .none
        imported = nil
    }
}

// MARK: - Passcode Keypad Drafts

public struct PasscodeKeypadDraft: Sendable, Hashable {
    /// Ten images indexed by digit 0...9.
    public var digits: [Data?]
    public var restore: Bool

    public init(digits: [Data?] = Array(repeating: nil, count: 10), restore: Bool = false) {
        self.digits = digits
        self.restore = restore
    }

    public var filledCount: Int {
        digits.compactMap { $0 }.count
    }

    public var isComplete: Bool {
        filledCount == 10 && !restore
    }

    public var hasPendingWork: Bool {
        restore || filledCount > 0
    }

    public mutating func reset() {
        digits = Array(repeating: nil, count: 10)
        restore = false
    }
}

// MARK: - Dialer Keypad Drafts

public enum DialerDraftSource: String, Sendable, Hashable, Codable {
    case none
    case deviceKeys
    case importedTheme
}

public struct DialerKeypadDraft: Sendable, Hashable {
    public var source: DialerDraftSource
    public var keys: [DialerKeyItem]
    public var appearance: DialerAppearanceStyle
    public var size: DialerKeySize
    public var customWidth: Double
    public var customHeight: Double
    public var circleMask: Bool
    public var restore: Bool
    /// Explicit user intent to write the staged keys. Loading current device keys
    /// or importing a theme does not make a write pending on its own.
    public var applyRequested: Bool

    public init(
        source: DialerDraftSource = .none,
        keys: [DialerKeyItem] = [],
        appearance: DialerAppearanceStyle = .light,
        size: DialerKeySize = .defaultSize,
        customWidth: Double = 205,
        customHeight: Double = 205,
        circleMask: Bool = true,
        restore: Bool = false,
        applyRequested: Bool = false
    ) {
        self.source = source
        self.keys = keys
        self.appearance = appearance
        self.size = size
        self.customWidth = customWidth
        self.customHeight = customHeight
        self.circleMask = circleMask
        self.restore = restore
        self.applyRequested = applyRequested
    }

    public var customSize: CGSize? {
        guard size == .custom else { return nil }
        return CGSize(width: customWidth, height: customHeight)
    }

    public var activeKeyCount: Int {
        keys.filter { !$0.imageData.isEmpty }.count
    }

    public var hasPendingWork: Bool {
        restore || (applyRequested && activeKeyCount > 0)
    }

    public mutating func reset() {
        source = .none
        keys = []
        appearance = .light
        size = .defaultSize
        customWidth = 205
        customHeight = 205
        circleMask = true
        restore = false
        applyRequested = false
    }
}

// MARK: - Launch & Keypads View Model

@MainActor
@Observable
public final class LaunchKeypadsViewModel {
    private let registry: MediaAccessRegistry
    private let launchArtworkEngine: any LaunchArtworkEngineProtocol
    private let passcodeEngine: any PasscodeKeypadEngineProtocol
    private let dialerEngine: any DialerKeypadEngineProtocol

    // Availability
    public private(set) var authorization = MediaAuthorizationState(
        rootProviderConnected: false,
        captureProviderConnected: false
    )

    // Launch artwork
    public private(set) var apps: [MediaTargetApp] = []
    public var selectedAppID: String?
    public private(set) var artworkState: LaunchArtworkState?
    public var artworkDraft = LaunchArtworkDraft()

    // Passcode keypad
    public private(set) var passcodeSnapshot: PasscodeKeypadSnapshot?
    public var passcodeDraft = PasscodeKeypadDraft()

    // Dialer keypad
    public private(set) var dialerDeviceKeys: [DialerKeyItem] = []
    public var dialerDraft = DialerKeypadDraft()

    // Async activity
    public private(set) var isLoadingArtwork = false
    public private(set) var isLoadingPasscode = false
    public private(set) var isLoadingDialer = false
    public private(set) var isApplying = false

    // Results
    public private(set) var lastApplyResult: MediaApplyResult?
    public var errorMessage: String? {
        didSet { if errorMessage != nil { errorToken &+= 1 } }
    }
    public private(set) var errorToken = 0

    public init(
        registry: MediaAccessRegistry,
        launchArtworkEngine: any LaunchArtworkEngineProtocol,
        passcodeEngine: any PasscodeKeypadEngineProtocol,
        dialerEngine: any DialerKeypadEngineProtocol
    ) {
        self.registry = registry
        self.launchArtworkEngine = launchArtworkEngine
        self.passcodeEngine = passcodeEngine
        self.dialerEngine = dialerEngine
    }

    // MARK: - Availability

    public var canTouchPrivateTargets: Bool { authorization.canTouchPrivateTargets }

    public var selectedApp: MediaTargetApp? {
        apps.first { $0.id == selectedAppID }
    }

    public func refreshAuthorization() {
        authorization = MediaAuthorizationState(
            rootProviderConnected: registry.isRootConnected,
            captureProviderConnected: registry.isCaptureConnected,
            rootReason: registry.isRootConnected
                ? nil
                : NSLocalizedString("media.authorization.root_missing", comment: ""),
            captureReason: registry.captureUnavailableReason
        )
    }

    // MARK: - Loading

    public func loadInitialState() async {
        refreshAuthorization()
        guard canTouchPrivateTargets else { return }
        await loadApps()
        await inspectArtwork()
        await inspectPasscodeKeypad()
    }

    public func loadApps() async {
        guard canTouchPrivateTargets else {
            apps = []
            selectedAppID = nil
            return
        }
        do {
            try await registry.prepareRoots()
            apps = (try registry.requireRoot()).installedApps()
            if selectedAppID == nil || !apps.contains(where: { $0.id == selectedAppID }) {
                selectedAppID = apps.first?.id
            }
            errorMessage = nil
        } catch {
            apps = []
            selectedAppID = nil
            errorMessage = MediaErrorText.describe(error)
        }
    }

    public func inspectArtwork() async {
        guard canTouchPrivateTargets else {
            artworkState = nil
            return
        }
        guard let app = selectedApp else {
            artworkState = nil
            return
        }
        isLoadingArtwork = true
        defer { isLoadingArtwork = false }

        do {
            try await registry.prepareRoots()
            artworkState = try await launchArtworkEngine.inspect(app: app)
            errorMessage = nil
        } catch {
            artworkState = nil
            errorMessage = MediaErrorText.describe(error)
        }
    }

    public func exportCurrentArtwork() async throws -> Data {
        guard let app = selectedApp else {
            throw MediaAccessError.unknownApplication(selectedAppID ?? "")
        }
        try await registry.prepareRoots()
        return try await launchArtworkEngine.exportCurrentImage(for: app)
    }

    public func inspectPasscodeKeypad() async {
        guard canTouchPrivateTargets else {
            passcodeSnapshot = nil
            return
        }
        isLoadingPasscode = true
        defer { isLoadingPasscode = false }

        do {
            try await registry.prepareRoots()
            passcodeSnapshot = try await passcodeEngine.inspect()
            errorMessage = nil
        } catch {
            passcodeSnapshot = nil
            errorMessage = MediaErrorText.describe(error)
        }
    }

    /// Reads the ten existing dialer key images into the page draft.
    public func loadDialerKeysFromDevice() async {
        guard canTouchPrivateTargets else {
            errorMessage = NSLocalizedString("media.authorization.root_missing", comment: "")
            return
        }
        isLoadingDialer = true
        defer { isLoadingDialer = false }

        do {
            try await registry.prepareRoots()
            let root = try registry.requireRoot().phoneContainerRoot()
            let keys = try await dialerEngine.loadKeys(
                in: root,
                appearance: dialerDraft.appearance,
                size: dialerDraft.size,
                customSize: dialerDraft.customSize
            )
            dialerDeviceKeys = keys
            dialerDraft.keys = keys
            dialerDraft.source = .deviceKeys
            dialerDraft.applyRequested = false
            errorMessage = nil
        } catch {
            dialerDeviceKeys = []
            errorMessage = MediaErrorText.describe(error)
        }
    }

    /// Reads a ten-key theme directory the user picked. This is an import, not a device write.
    public func importDialerTheme(from directoryURL: URL, isCurrent: @MainActor () -> Bool = { true }) async {
        isLoadingDialer = true
        defer { isLoadingDialer = false }

        do {
            // Copy off-main: a large picked tree must not freeze UI.
            let staged = try await Task.detached(priority: .userInitiated) {
                try MediaDocumentImport.stageDirectory(at: directoryURL, prefix: "dialer-theme")
            }.value
            defer { MediaDocumentImport.discardStagedDirectory(staged) }

            let keys = try await dialerEngine.importThemeDirectory(
                staged,
                appearance: dialerDraft.appearance
            )
            guard isCurrent() else { return }
            guard fitsStagedBudget(replacing: dialerKeysBytes, with: Self.bytes(of: keys)) else {
                errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
                return
            }
            dialerDraft.keys = keys
            dialerDraft.source = .importedTheme
            dialerDraft.applyRequested = false
            errorMessage = nil
        } catch {
            if isCurrent() {
                errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    /// Imports a single key image into the dialer draft.
    public func replaceDialerKey(_ keyID: DialerKeyID, with imported: MediaImportedFile) {
        let oldBytes = dialerDraft.keys.first { $0.keyID == keyID }?.imageData.count ?? 0
        guard fitsStagedBudget(replacing: oldBytes, with: imported.data.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        var keys = dialerDraft.keys
        if let index = keys.firstIndex(where: { $0.keyID == keyID }) {
            keys[index].imageData = imported.data
        } else {
            keys.append(DialerKeyItem(keyID: keyID, imageData: imported.data, originalImageData: Data()))
        }
        dialerDraft.keys = keys.sorted { lhs, rhs in
            guard let l = DialerKeyID.allCases.firstIndex(of: lhs.keyID),
                  let r = DialerKeyID.allCases.firstIndex(of: rhs.keyID) else { return false }
            return l < r
        }
        dialerDraft.source = .importedTheme
        dialerDraft.applyRequested = true
    }

    /// Stages the currently loaded or imported dialer keys for writing.
    public func stageDialerApply() {
        guard dialerDraft.activeKeyCount > 0 else {
            errorMessage = NSLocalizedString("media.keypads.dialer_no_keys", comment: "")
            return
        }
        dialerDraft.applyRequested = true
        dialerDraft.restore = false
        errorMessage = nil
    }

    // MARK: - Draft Mutations

    /// Aggregate staged-bytes budget (stage 19, mirrors audio):
    /// per-file 64MB caps alone allowed >1.4GB of drafts.
    private static func bytes(of keys: [DialerKeyItem]) -> Int {
        keys.reduce(0) { $0 + $1.imageData.count + $1.originalImageData.count }
    }
    private var dialerKeysBytes: Int { Self.bytes(of: dialerDraft.keys) }
    private var stagedDraftBytes: Int {
        (artworkDraft.imported?.data.count ?? 0)
            + passcodeDraft.digits.compactMap { $0 }.reduce(0) { $0 + $1.count }
            + dialerKeysBytes
    }
    private func fitsStagedBudget(replacing oldBytes: Int, with newBytes: Int) -> Bool {
        stagedDraftBytes - oldBytes + newBytes <= 256 * 1024 * 1024
    }

    public func stageArtworkApply(imported: MediaImportedFile) {
        guard fitsStagedBudget(
            replacing: artworkDraft.imported?.data.count ?? 0,
            with: imported.data.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        artworkDraft.action = .apply
        artworkDraft.imported = imported
    }

    public func stageArtworkRestore() {
        artworkDraft.action = .restore
        artworkDraft.imported = nil
    }

    public func discardArtworkDraft() {
        artworkDraft.reset()
    }

    public func setPasscodeDigit(_ digit: Int, data: Data?) {
        guard passcodeDraft.digits.indices.contains(digit) else { return }
        if let data,
           !fitsStagedBudget(
               replacing: passcodeDraft.digits[digit]?.count ?? 0,
               with: data.count) {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        passcodeDraft.digits[digit] = data
        if data != nil {
            passcodeDraft.restore = false
        }
    }

    public func setPasscodeRestore(_ value: Bool) {
        passcodeDraft.restore = value
        if value {
            passcodeDraft.digits = Array(repeating: nil, count: 10)
        }
    }

    public func discardPasscodeDraft() {
        passcodeDraft.reset()
    }

    public func setDialerRestore(_ value: Bool) {
        dialerDraft.restore = value
        if value {
            dialerDraft.keys = []
            dialerDraft.source = .none
            dialerDraft.applyRequested = false
        }
    }

    public func discardDialerDraft() {
        dialerDraft.reset()
    }

    // MARK: - Pending Work

    public var hasPendingWork: Bool {
        artworkDraft.hasPendingWork || passcodeDraft.hasPendingWork || dialerDraft.hasPendingWork
    }

    public var pendingDraftCount: Int {
        (artworkDraft.hasPendingWork ? 1 : 0)
            + (passcodeDraft.hasPendingWork ? 1 : 0)
            + (dialerDraft.hasPendingWork ? 1 : 0)
    }

    public var canApply: Bool {
        canTouchPrivateTargets && hasPendingWork && !isApplying
    }

    public func discardAllDrafts() {
        artworkDraft.reset()
        passcodeDraft.reset()
        dialerDraft.reset()
    }

    // MARK: - Apply

    public func apply() async {
        guard !isApplying else { return }
        guard canTouchPrivateTargets else {
            errorMessage = NSLocalizedString("media.authorization.root_missing", comment: "")
            return
        }
        guard hasPendingWork else { return }

        isApplying = true
        defer { isApplying = false }

        do {
            try await registry.prepareRoots()
        } catch {
            let reason = MediaErrorText.describe(error)
            errorMessage = reason
            lastApplyResult = MediaApplyResult(steps: [
                MediaApplyStep(
                    id: "authorization",
                    title: NSLocalizedString("media.apply.step.authorization", comment: ""),
                    outcome: .failed(reason: reason)
                )
            ])
            return
        }

        var steps: [MediaApplyStep] = []
        steps.append(contentsOf: await applyArtworkDraft())
        steps.append(contentsOf: await applyPasscodeDraft())
        steps.append(contentsOf: await applyDialerDraft())

        let result = MediaApplyResult(steps: steps)
        lastApplyResult = result

        guard !result.verified else {
            errorMessage = nil
            await inspectArtwork()
            await inspectPasscodeKeypad()
            return
        }

        // Retain uncommitted drafts so the user can retry or discard them.
        let reasons = result.failureReasons
        errorMessage = reasons.isEmpty ? nil : reasons.joined(separator: "\n")
    }

    private func applyArtworkDraft() async -> [MediaApplyStep] {
        guard artworkDraft.hasPendingWork else { return [] }
        let title = NSLocalizedString("media.launch.step.artwork", comment: "")

        guard let app = selectedApp else {
            return [
                MediaApplyStep(
                    id: "artwork.noApp",
                    title: title,
                    outcome: .failed(reason: NSLocalizedString("media.launch.no_app_selected", comment: ""))
                )
            ]
        }

        do {
            switch artworkDraft.action {
            case .apply:
                guard let imported = artworkDraft.imported, !imported.isEmpty else {
                    return [
                        MediaApplyStep(
                            id: "artwork.apply",
                            title: title,
                            outcome: .failed(reason: NSLocalizedString("media.launch.missing_import", comment: ""))
                        )
                    ]
                }
                let result = try await launchArtworkEngine.apply(photoData: imported.data, to: app)
                let outcome = MediaReceiptSummary.verified(result)
                if outcome.isSuccess { artworkDraft.reset() }
                return [MediaApplyStep(id: "artwork.apply", title: "\(title) · \(app.name)", outcome: outcome)]

            case .restore:
                let result = try await launchArtworkEngine.restore(app: app)
                let outcome = MediaReceiptSummary.verified(result)
                if outcome.isSuccess { artworkDraft.reset() }
                return [MediaApplyStep(id: "artwork.restore", title: "\(title) · \(app.name)", outcome: outcome)]

            case .none:
                return []
            }
        } catch {
            return [
                MediaApplyStep(
                    id: "artwork.failed",
                    title: "\(title) · \(app.name)",
                    outcome: .failed(reason: MediaErrorText.describe(error))
                )
            ]
        }
    }

    private func applyPasscodeDraft() async -> [MediaApplyStep] {
        guard passcodeDraft.hasPendingWork else { return [] }
        let title = NSLocalizedString("media.keypads.step.passcode", comment: "")

        do {
            if passcodeDraft.restore {
                let report = try await passcodeEngine.restore()
                let outcome = MediaReceiptSummary.verified(report)
                if outcome.isSuccess { passcodeDraft.reset() }
                return [MediaApplyStep(id: "passcode.restore", title: title, outcome: outcome)]
            }

            guard passcodeDraft.isComplete else {
                return [
                    MediaApplyStep(
                        id: "passcode.apply",
                        title: title,
                        outcome: .failed(reason: NSLocalizedString("media.keypads.passcode_incomplete", comment: ""))
                    )
                ]
            }

            let digits = passcodeDraft.digits.compactMap { $0 }
            let report = try await passcodeEngine.apply(digits: digits)
            let outcome = MediaReceiptSummary.verified(report)
            if outcome.isSuccess { passcodeDraft.reset() }
            return [MediaApplyStep(id: "passcode.apply", title: title, outcome: outcome)]
        } catch {
            return [
                MediaApplyStep(
                    id: "passcode.failed",
                    title: title,
                    outcome: .failed(reason: MediaErrorText.describe(error))
                )
            ]
        }
    }

    private func applyDialerDraft() async -> [MediaApplyStep] {
        guard dialerDraft.hasPendingWork else { return [] }
        let title = NSLocalizedString("media.keypads.step.dialer", comment: "")

        do {
            let root = try registry.requireRoot().phoneContainerRoot()

            if dialerDraft.restore {
                let report = try await dialerEngine.restore(in: root)
                let outcome = MediaReceiptSummary.verified(report)
                if outcome.isSuccess { dialerDraft.reset() }
                return [MediaApplyStep(id: "dialer.restore", title: title, outcome: outcome)]
            }

            guard dialerDraft.activeKeyCount > 0 else {
                return [
                    MediaApplyStep(
                        id: "dialer.apply",
                        title: title,
                        outcome: .failed(reason: NSLocalizedString("media.keypads.dialer_no_keys", comment: ""))
                    )
                ]
            }

            let report = try await dialerEngine.apply(
                keys: dialerDraft.keys,
                in: root,
                size: dialerDraft.size,
                customSize: dialerDraft.customSize,
                circleMask: dialerDraft.circleMask
            )
            let outcome = MediaReceiptSummary.verified(report)
            if outcome.isSuccess { dialerDraft.reset() }
            return [MediaApplyStep(id: "dialer.apply", title: title, outcome: outcome)]
        } catch {
            return [
                MediaApplyStep(
                    id: "dialer.failed",
                    title: title,
                    outcome: .failed(reason: MediaErrorText.describe(error))
                )
            ]
        }
    }
}
