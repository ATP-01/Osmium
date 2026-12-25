import Foundation
import Observation

extension Notification.Name {
    /// Posted after the stored active theme changes so accent consumers
    /// (AppContainer / Settings tab) can reload it.
    public static let osmiumActiveThemeDidChange = Notification.Name("Osmium.activeThemeDidChange")
}

/// Page-local draft state for the local theme library.
///
/// Every mutating repository call is staged as a page-local write intent and only reaches the
/// repository from `apply()`. Export, digest verification and inspection stay immediate.
@MainActor
@Observable
public final class ThemeLibraryViewModel {
    // MARK: - Draft model

    public struct PendingInstall: Sendable, Hashable {
        public let fileName: String
        public let data: Data
        public let parsed: ThemePackage
        public var activate: Bool
    }

    public enum WriteIntent: Sendable, Hashable, Identifiable {
        case install(PendingInstall)
        case setActive(identifier: String)
        case delete(identifier: String)
        case restorePreviousInstallation
        case restoreDefault

        public var slot: String {
            switch self {
            case .install: return "install"
            case .setActive: return "set-active"
            case .delete(let identifier): return "delete:\(identifier)"
            case .restorePreviousInstallation: return "restore-previous"
            case .restoreDefault: return "restore-default"
            }
        }

        public var id: String { slot }

        public var subjectIdentifier: String? {
            switch self {
            case .install(let pending): return pending.parsed.identifier
            case .setActive(let identifier): return identifier
            case .delete(let identifier): return identifier
            case .restorePreviousInstallation, .restoreDefault: return nil
            }
        }
    }

    public struct IntentOutcome: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public let intent: WriteIntent
        public let isFailure: Bool
        public let reason: String?
    }

    public struct ExportShare: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public let url: URL
        public let fileName: String
        public let byteCount: Int
        public let sha256: String
    }

    public struct DigestReport: Sendable, Hashable {
        public let identifier: String
        public let digest: ThemeResourceDigest
    }

    // MARK: - Stored state

    private let repository: any ThemeRepositoryProtocol

    public private(set) var themes: [ThemePackage] = []
    public private(set) var activeThemeID: String = ThemeSelection.defaultID
    public private(set) var activeTheme: ThemePackage?

    /// Page-local write intents, executed in this order by `apply()`.
    public private(set) var queuedIntents: [WriteIntent] = []
    /// Draft export name; empty keeps the stored theme name. Export is immediate, not a write intent.
    public private(set) var exportNameDraft: String = ""

    public private(set) var isLoading = false
    public private(set) var isApplying = false
    public private(set) var isReadingDocument = false
    public private(set) var isExporting = false
    public private(set) var isVerifying = false
    public private(set) var isBusy = false

    public private(set) var loadError: String?
    public private(set) var draftError: String?
    public private(set) var applyError: String?
    public private(set) var exportError: String?
    public private(set) var verifyError: String?

    public private(set) var outcomes: [IntentOutcome] = []
    public private(set) var applyReceipt: ThemeInstallReceipt?
    public private(set) var restoreReceipt: ThemeRestoreReceipt?
    public private(set) var lastInstallReceipt: ThemeInstallReceipt?
    public private(set) var didApplySuccessfully = false
    public private(set) var digestReport: DigestReport?
    public private(set) var exportShare: ExportShare?

    public init(repository: any ThemeRepositoryProtocol) {
        self.repository = repository
    }

    // MARK: - Derived state

    public var isOperating: Bool { isBusy || isApplying }

    public var pendingInstall: PendingInstall? {
        for intent in queuedIntents {
            if case .install(let pending) = intent { return pending }
        }
        return nil
    }

    public var draftActiveIdentifier: String {
        for intent in queuedIntents.reversed() {
            if case .setActive(let identifier) = intent { return identifier }
        }
        return activeThemeID
    }

    public var hasModifiedDraft: Bool {
        !queuedIntents.isEmpty
    }

    public var canApply: Bool {
        hasModifiedDraft && !isOperating
    }

    public var isEmptyLibrary: Bool {
        themes.isEmpty
    }

    public var canStageRestorePrevious: Bool {
        lastInstallReceipt != nil || queuedIntents.contains { intent in
            if case .install = intent { return true }
            return false
        }
    }

    public func isQueued(_ intent: WriteIntent) -> Bool {
        queuedIntents.contains { $0.slot == intent.slot }
    }

    // MARK: - Draft staging

    /// Reads and parses a `.wqtheme` document, then stages an install intent. Nothing is written.
    public func prepareImport(from url: URL) async {
        guard !isOperating else { return }
        isReadingDocument = true
        isBusy = true
        draftError = nil
        defer {
            isReadingDocument = false
            isBusy = false
        }
        do {
            let data = try SettingsDocumentReader.readData(
                from: url,
                byteLimit: ThemePackageParser.maxByteLimit
            )
            let parsed = try repository.parseAndValidate(data: data)
            stageInstall(
                PendingInstall(
                    fileName: url.lastPathComponent,
                    data: data,
                    parsed: parsed,
                    activate: true
                )
            )
        } catch {
            draftError = SettingsTransferErrorText.describe(error)
        }
    }

    public func reportImportPickerFailure(message: String) {
        draftError = message
    }

    public func setActivateOnInstall(_ isOn: Bool) {
        guard !isApplying else { return }
        guard let index = queuedIntents.firstIndex(where: { intent in
            if case .install = intent { return true }
            return false
        }) else { return }
        guard case .install(var pending) = queuedIntents[index] else { return }
        pending.activate = isOn
        var next = queuedIntents
        next[index] = .install(pending)
        if isOn {
            // An activating install is the newest explicit choice and replaces an older selection draft.
            next.removeAll { intent in
                if case .setActive = intent { return true }
                return false
            }
        }
        queuedIntents = next
    }

    public func setExportNameDraft(_ name: String) {
        exportNameDraft = name
    }

    public func selectTheme(_ identifier: String) {
        guard !isApplying else { return }
        var next = queuedIntents.filter { intent in
            switch intent {
            case .setActive: return false
            case .restoreDefault: return false
            case .delete(let target): return target != identifier
            case .install, .restorePreviousInstallation: return true
            }
        }
        // Selecting a theme after an activating import overrides that import's activation choice.
        for index in next.indices {
            if case .install(var pending) = next[index], pending.activate {
                pending.activate = false
                next[index] = .install(pending)
            }
        }
        if identifier != activeThemeID {
            next.append(.setActive(identifier: identifier))
        }
        queuedIntents = next
        applyError = nil
        didApplySuccessfully = false
    }

    public func stageDelete(identifier: String) {
        guard !isApplying else { return }
        guard let theme = themes.first(where: { $0.identifier == identifier }) else {
            draftError = ThemePackageError.themeNotFound(identifier).localizedDescription
            return
        }
        guard !theme.builtIn else {
            draftError = ThemePackageError.builtInThemeProtected(identifier).localizedDescription
            return
        }
        var next = queuedIntents.filter { intent in
            switch intent {
            case .setActive(let target): return target != identifier
            case .install, .restorePreviousInstallation, .restoreDefault, .delete: return true
            }
        }
        if !next.contains(where: { $0.slot == WriteIntent.delete(identifier: identifier).slot }) {
            next.append(.delete(identifier: identifier))
        }
        queuedIntents = next
        draftError = nil
        applyError = nil
        didApplySuccessfully = false
    }

    public func stageRestoreDefault() {
        guard !isApplying else { return }
        var next = queuedIntents.filter { intent in
            switch intent {
            case .setActive, .restoreDefault: return false
            case .install, .delete, .restorePreviousInstallation: return true
            }
        }
        // A restore-to-default is the newest explicit choice and cancels an import's activation.
        for index in next.indices {
            if case .install(var pending) = next[index] {
                pending.activate = false
                next[index] = .install(pending)
            }
        }
        next.append(.restoreDefault)
        queuedIntents = next
        applyError = nil
        didApplySuccessfully = false
    }

    public func stageRestorePreviousInstallation() {
        guard !isApplying else { return }
        guard canStageRestorePrevious else {
            draftError = SettingsTransferVerificationError.previousInstallationUnavailable.localizedDescription
            return
        }
        var next = queuedIntents.filter { intent in
            switch intent {
            case .restorePreviousInstallation, .restoreDefault, .setActive: return false
            case .install, .delete: return true
            }
        }
        next.append(.restorePreviousInstallation)
        queuedIntents = next
        draftError = nil
        applyError = nil
        didApplySuccessfully = false
    }

    public func removeIntent(_ intent: WriteIntent) {
        guard !isApplying else { return }
        queuedIntents.removeAll { $0.slot == intent.slot }
    }

    public func discardDraft() {
        guard !isApplying else { return }
        queuedIntents = []
        exportNameDraft = ""
        draftError = nil
        applyError = nil
        didApplySuccessfully = false
    }

    private func stageInstall(_ pending: PendingInstall) {
        var next = queuedIntents.filter { intent in
            if case .install = intent { return false }
            return true
        }
        next.insert(.install(pending), at: 0)
        if pending.activate {
            next.removeAll { intent in
                if case .setActive = intent { return true }
                return false
            }
        }
        queuedIntents = next
        applyReceipt = nil
        restoreReceipt = nil
        outcomes = []
        didApplySuccessfully = false
        applyError = nil
        draftError = nil
    }

    // MARK: - Immediate read-only operations

    public func refresh() async {
        guard !isOperating else { return }
        await loadLibrary()
    }

    private func loadLibrary() async {
        isLoading = true
        isBusy = true
        loadError = nil
        defer {
            isLoading = false
            isBusy = false
        }
        do {
            if let local = repository as? LocalThemeRepository {
                try? await local.seedBuiltInThemes()
            }
            themes = try await repository.listThemes()
            activeThemeID = try await repository.activeThemeID()
            activeTheme = try await repository.activeTheme()
        } catch {
            loadError = SettingsTransferErrorText.describe(error)
        }
    }

    public func exportTheme(id: String) async {
        guard !isOperating else { return }
        isExporting = true
        isBusy = true
        exportError = nil
        exportShare = nil
        defer {
            isExporting = false
            isBusy = false
        }
        do {
            let override = exportNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let data = try await repository.exportTheme(
                id: id,
                overrideName: override.isEmpty ? nil : override
            )
            // Re-read the exported bytes through the parser so a broken export never reaches share.
            _ = try repository.parseAndValidate(data: data)
            let digest = ConfigBundleCodec.sha256Hex(data)
            let storedName = themes.first { $0.identifier == id }?.name ?? id
            let fileName = ThemeNaming.exportFileName(for: override.isEmpty ? storedName : override)
            let url = try SettingsExportFileWriter.write(data, fileName: fileName, expectedSHA256: digest)
            exportShare = ExportShare(
                url: url,
                fileName: fileName,
                byteCount: data.count,
                sha256: digest
            )
        } catch {
            exportError = SettingsTransferErrorText.describe(error)
        }
    }

    public func verifyTheme(id: String) async {
        guard !isOperating else { return }
        isVerifying = true
        isBusy = true
        verifyError = nil
        digestReport = nil
        defer {
            isVerifying = false
            isBusy = false
        }
        do {
            let digest = try await repository.verifyInstalledTheme(id: id)
            digestReport = DigestReport(identifier: id, digest: digest)
        } catch {
            verifyError = SettingsTransferErrorText.describe(error)
        }
    }

    // MARK: - Apply

    /// Runs the queued write intents in order. A failed intent stays queued together with every
    /// intent behind it so a retry never re-runs a write that already succeeded.
    public func apply() async {
        guard canApply else { return }
        isApplying = true
        applyError = nil
        applyReceipt = nil
        restoreReceipt = nil
        outcomes = []
        didApplySuccessfully = false
        defer { isApplying = false }

        var remaining = queuedIntents
        var failureReason: String?

        while !remaining.isEmpty {
            let intent = remaining.removeFirst()
            do {
                try await perform(intent)
                outcomes.append(IntentOutcome(intent: intent, isFailure: false, reason: nil))
            } catch {
                let reason = SettingsTransferErrorText.describe(error)
                failureReason = reason
                outcomes.append(IntentOutcome(intent: intent, isFailure: true, reason: reason))
                // Keep the failed intent first so a retry resumes exactly where it stopped.
                remaining.insert(intent, at: 0)
                break
            }
        }

        queuedIntents = remaining
        await loadLibrary()

        if let failureReason {
            applyError = failureReason
        } else {
            didApplySuccessfully = true
            NotificationCenter.default.post(name: .osmiumActiveThemeDidChange, object: nil)
        }
    }

    private func perform(_ intent: WriteIntent) async throws {
        switch intent {
        case .install(let pending):
            let receipt = try await repository.installTheme(
                data: pending.data,
                activate: pending.activate
            )
            // Independent reread: the installed file must match the parsed digest.
            let verified = try await repository.verifyInstalledTheme(id: receipt.theme.identifier)
            guard verified.rawPayloadSHA256 == pending.parsed.digest.rawPayloadSHA256,
                  verified.canonicalJSONSHA256 == pending.parsed.digest.canonicalJSONSHA256 else {
                throw SettingsTransferVerificationError.themeDigestMismatch(
                    identifier: receipt.theme.identifier
                )
            }
            let expectedActive = pending.activate
                ? receipt.theme.identifier
                : receipt.previousActiveThemeID
            let rereadID = try await repository.activeThemeID()
            guard rereadID == expectedActive else {
                throw SettingsTransferVerificationError.activeThemeMismatch(
                    expected: expectedActive,
                    actual: rereadID
                )
            }
            applyReceipt = receipt
            lastInstallReceipt = receipt

        case .setActive(let identifier):
            try await repository.setActiveTheme(id: identifier)
            let rereadID = try await repository.activeThemeID()
            guard rereadID == identifier else {
                throw SettingsTransferVerificationError.activeThemeMismatch(
                    expected: identifier,
                    actual: rereadID
                )
            }

        case .delete(let identifier):
            let receipt = try await repository.deleteTheme(id: identifier)
            try await verifyRestore(receipt, removedIdentifier: identifier)

        case .restorePreviousInstallation:
            guard let receipt = lastInstallReceipt else {
                throw SettingsTransferVerificationError.previousInstallationUnavailable
            }
            let restored = try await repository.restorePreviousInstallation(receipt: receipt)
            try await verifyRestore(restored, removedIdentifier: receipt.theme.identifier)
            lastInstallReceipt = nil

        case .restoreDefault:
            let receipt = try await repository.restoreDefaultTheme()
            try await verifyRestore(receipt, removedIdentifier: nil)
        }
    }

    private func verifyRestore(
        _ receipt: ThemeRestoreReceipt,
        removedIdentifier: String?
    ) async throws {
        let rereadID = try await repository.activeThemeID()
        guard rereadID == receipt.activeThemeID else {
            throw SettingsTransferVerificationError.activeThemeMismatch(
                expected: receipt.activeThemeID,
                actual: rereadID
            )
        }
        if let removed = removedIdentifier,
           receipt.removedImportedIdentifier == removed,
           receipt.restoredTheme == nil {
            // The imported file must really be gone from the reread library.
            let listed = try await repository.listThemes()
            guard !listed.contains(where: { $0.identifier == removed && !$0.builtIn }) else {
                throw SettingsTransferVerificationError.importedThemeStillPresent(identifier: removed)
            }
        }
        restoreReceipt = receipt
    }
}
