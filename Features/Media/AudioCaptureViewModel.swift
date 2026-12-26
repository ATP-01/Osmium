// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Page-local draft for a single app sound entry.
///
/// Replacements and removals are staged here; the repository only sees them when
/// the user taps Apply.
public struct AppSoundDraft: Identifiable, Sendable, Hashable {
    public enum Action: String, Sendable, Hashable, Codable {
        case none
        case replace
        case restore
        case removeAdded
    }

    public let entry: AppSoundEntry
    public var action: Action
    public var imported: MediaImportedFile?

    public var id: String { entry.id }

    public init(entry: AppSoundEntry, action: Action = .none, imported: MediaImportedFile? = nil) {
        self.entry = entry
        self.action = action
        self.imported = imported
    }

    public var hasPendingWork: Bool { action != .none }
}

/// A brand-new named sound that only exists as a draft until Apply.
public struct NewNamedSoundDraft: Identifiable, Sendable, Hashable {
    public let id: UUID
    public var name: String
    public var imported: MediaImportedFile?

    public init(id: UUID = UUID(), name: String = "", imported: MediaImportedFile? = nil) {
        self.id = id
        self.name = name
        self.imported = imported
    }

    public var hasPendingWork: Bool {
        imported != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Staged call disclosure tone change.
public enum CallToneDraftMode: String, Sendable, Hashable, Codable {
    case unchanged
    case silence
    case restore
}

public struct CallToneDraft: Sendable, Hashable {
    public var mode: CallToneDraftMode
    public var lockAfterSilence: Bool
    public var unlock: Bool

    public init(mode: CallToneDraftMode = .unchanged, lockAfterSilence: Bool = false, unlock: Bool = false) {
        self.mode = mode
        self.lockAfterSilence = lockAfterSilence
        self.unlock = unlock
    }

    public var hasPendingWork: Bool {
        mode != .unchanged || unlock
    }

    public mutating func reset() {
        mode = .unchanged
        lockAfterSilence = false
        unlock = false
    }
}

public enum CaptureImportDraft: Sendable, Hashable {
    case logText(String)
    case records(Data)
}

// MARK: - Audio & Capture View Model

@MainActor
@Observable
public final class AudioCaptureViewModel {
    // Dependencies
    private let registry: MediaAccessRegistry
    private let soundRepository: any SoundRepositoryProtocol
    private let captureStore: any CaptureStoreProtocol

    // Availability
    public private(set) var authorization = MediaAuthorizationState(
        rootProviderConnected: false,
        captureProviderConnected: false
    )

    // App sound scanning
    public private(set) var apps: [MediaTargetApp] = []
    public var selectedAppID: String?
    public private(set) var entries: [AppSoundEntry] = []
    public private(set) var scanPartial = false
    public private(set) var selections: [String: AppSoundSelection] = [:]

    // Page-local drafts
    public private(set) var soundDrafts: [String: AppSoundDraft] = [:]
    public private(set) var newSoundDrafts: [NewNamedSoundDraft] = []
    public var callToneDraft = CallToneDraft()
    public private(set) var captureImportDraft: CaptureImportDraft?

    // Call tone device state
    public private(set) var callToneInspection: CallToneInspection?

    // Capture store state
    public private(set) var capturedSounds: [CapturedNotificationSound] = []
    public private(set) var captureState: CaptureSessionState = .idle
    public private(set) var captureUnavailableReason: String?

    // Async activity
    public private(set) var isScanning = false
    public private(set) var isInspecting = false
    public private(set) var isApplying = false
    public private(set) var isCapturing = false

    // Results
    public private(set) var lastApplyResult: MediaApplyResult?
    public var errorMessage: String? {
        didSet { if errorMessage != nil { errorToken &+= 1 } }
    }
    public private(set) var errorToken = 0

    @ObservationIgnored private var liveCaptureTask: Task<Void, Never>?
    @ObservationIgnored private var liveSessionID: UUID?

    public init(
        registry: MediaAccessRegistry,
        soundRepository: any SoundRepositoryProtocol,
        captureStore: any CaptureStoreProtocol
    ) {
        self.registry = registry
        self.soundRepository = soundRepository
        self.captureStore = captureStore
    }

    // MARK: - Availability

    public var canTouchPrivateTargets: Bool { authorization.canTouchPrivateTargets }
    public var canCaptureLive: Bool { authorization.canCaptureLive }

    public var isLiveCaptureRunning: Bool {
        isCapturing || captureState.isRunning
    }

    public var selectedApp: MediaTargetApp? {
        apps.first { $0.id == selectedAppID }
    }

    public func refreshAuthorization() {
        let rootReason = registry.isRootConnected
            ? nil
            : NSLocalizedString("media.authorization.root_missing", comment: "")
        let captureReason = registry.captureUnavailableReason
        authorization = MediaAuthorizationState(
            rootProviderConnected: registry.isRootConnected,
            captureProviderConnected: registry.isCaptureConnected,
            rootReason: rootReason,
            captureReason: captureReason
        )
        captureUnavailableReason = captureReason
    }

    // MARK: - Loading

    public func loadInitialState() async {
        refreshAuthorization()
        await refreshCapturedSounds()
        await refreshCaptureState()
        guard canTouchPrivateTargets else { return }
        await loadApps()
        await scanSelectedApp()
        await inspectCallTones()
    }

    /// Reads captured sounds from the local CaptureStore. Always available.
    public func refreshCapturedSounds() async {
        capturedSounds = await captureStore.allSounds()
    }

    public func refreshCaptureState() async {
        captureState = await captureStore.state()
    }

    public func loadApps() async {
        guard canTouchPrivateTargets else {
            apps = []
            selectedAppID = nil
            return
        }
        do {
            try await registry.prepareRoots()
            let provider = try registry.requireRoot()
            apps = provider.installedApps()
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

    public func scanSelectedApp() async {
        guard canTouchPrivateTargets else {
            errorMessage = NSLocalizedString("media.authorization.root_missing", comment: "")
            return
        }
        guard let app = selectedApp else {
            entries = []
            errorMessage = NSLocalizedString("media.audio.no_app_selected", comment: "")
            return
        }

        isScanning = true
        defer { isScanning = false }

        do {
            try await registry.prepareRoots()
            // The engine's scan reports unreadable locations as a partial result,
            // so authorization is verified explicitly first. An unauthorized root
            // must never be presented as an empty sound list.
            _ = try registry.requireRoot().appContainerRoot(for: app)

            let result = try await soundRepository.scan(app: app)
            entries = result.files
            scanPartial = result.partial
            let validIDs = Set(result.files.map(\.id))
            soundDrafts = soundDrafts.filter { validIDs.contains($0.key) }
            selections = selections.filter { validIDs.contains($0.key) }
            errorMessage = nil
        } catch {
            entries = []
            selections = [:]
            errorMessage = MediaErrorText.describe(error)
        }
    }

    /// Reads current bytes, stream info, restore and override status for one entry.
    public func loadSelection(for entry: AppSoundEntry) async {
        guard let app = selectedApp else {
            errorMessage = NSLocalizedString("media.audio.no_app_selected", comment: "")
            return
        }
        do {
            try await registry.prepareRoots()
            _ = try registry.requireRoot().appContainerRoot(for: app)
            let selection = try await soundRepository.select(entry: entry, app: app)
            selections[entry.id] = selection
            errorMessage = nil
        } catch {
            selections[entry.id] = nil
            errorMessage = MediaErrorText.describe(error)
        }
    }

    public func inspectCallTones() async {
        guard canTouchPrivateTargets else {
            callToneInspection = nil
            return
        }
        isInspecting = true
        defer { isInspecting = false }

        do {
            try await registry.prepareRoots()
            let root = try registry.requireRoot().callToneRoot()
            callToneInspection = try await soundRepository.inspectCallTones(in: root)
            errorMessage = nil
        } catch {
            callToneInspection = nil
            errorMessage = MediaErrorText.describe(error)
        }
    }

    // MARK: - Draft Mutations (never write to the device)

    /// Aggregate staged-bytes budget (stage 18): per-file 64MB
    /// caps alone allowed ~2GB of drafts held at once.
    private var stagedDraftBytes: Int {
        var total = soundDrafts.values.reduce(0) { $0 + ($1.imported?.data.count ?? 0) }
        total += newSoundDrafts.reduce(0) { $0 + ($1.imported?.data.count ?? 0) }
        if case .records(let data) = captureImportDraft { total += data.count }
        if case .logText(let text) = captureImportDraft { total += text.utf8.count }
        return total
    }
    private func fitsStagedBudget(replacing oldBytes: Int, with newBytes: Int) -> Bool {
        stagedDraftBytes - oldBytes + newBytes <= 256 * 1024 * 1024
    }

    public func stageReplacement(for entry: AppSoundEntry, imported: MediaImportedFile) {
        guard fitsStagedBudget(
            replacing: soundDrafts[entry.id]?.imported?.data.count ?? 0,
            with: imported.data.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        var draft = soundDrafts[entry.id] ?? AppSoundDraft(entry: entry)
        draft.action = .replace
        draft.imported = imported
        soundDrafts[entry.id] = draft
    }

    public func stageRestore(for entry: AppSoundEntry) {
        var draft = soundDrafts[entry.id] ?? AppSoundDraft(entry: entry)
        draft.action = .restore
        draft.imported = nil
        soundDrafts[entry.id] = draft
    }

    public func stageRemoveAdded(for entry: AppSoundEntry) {
        var draft = soundDrafts[entry.id] ?? AppSoundDraft(entry: entry)
        draft.action = .removeAdded
        draft.imported = nil
        soundDrafts[entry.id] = draft
    }

    public func discardDraft(for entry: AppSoundEntry) {
        soundDrafts[entry.id] = nil
    }

    public func addNewSoundDraft() {
        // Aggregate bound: each draft can hold a 64MB import.
        guard newSoundDrafts.count < 32 else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        newSoundDrafts.append(NewNamedSoundDraft())
    }

    public func updateNewSoundDraft(id: UUID, name: String) {
        guard let index = newSoundDrafts.firstIndex(where: { $0.id == id }) else { return }
        newSoundDrafts[index].name = name
    }

    public func updateNewSoundDraft(id: UUID, imported: MediaImportedFile) {
        guard let index = newSoundDrafts.firstIndex(where: { $0.id == id }) else { return }
        guard fitsStagedBudget(
            replacing: newSoundDrafts[index].imported?.data.count ?? 0,
            with: imported.data.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        newSoundDrafts[index].imported = imported
        if newSoundDrafts[index].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            newSoundDrafts[index].name = imported.fileName
        }
    }

    public func removeNewSoundDraft(id: UUID) {
        newSoundDrafts.removeAll { $0.id == id }
    }

    public func setCallToneMode(_ mode: CallToneDraftMode) {
        callToneDraft.mode = mode
        if mode != .silence {
            callToneDraft.lockAfterSilence = false
        }
    }

    public func setCallToneLockAfterSilence(_ value: Bool) {
        callToneDraft.lockAfterSilence = value && callToneDraft.mode == .silence
    }

    public func setCallToneUnlock(_ value: Bool) {
        callToneDraft.unlock = value
    }

    public var hasPrivatePendingWork: Bool {
        soundDrafts.values.contains(where: \.hasPendingWork)
            || newSoundDrafts.contains(where: \.hasPendingWork)
            || callToneDraft.hasPendingWork
    }

    public var hasPendingWork: Bool {
        hasPrivatePendingWork || captureImportDraft != nil
    }

    public var pendingDraftCount: Int {
        soundDrafts.values.filter(\.hasPendingWork).count
            + newSoundDrafts.filter(\.hasPendingWork).count
            + (callToneDraft.hasPendingWork ? 1 : 0)
            + (captureImportDraft == nil ? 0 : 1)
    }

    public var canApply: Bool {
        hasPendingWork && !isApplying && (captureImportDraft != nil || canTouchPrivateTargets)
    }

    public func discardAllDrafts() {
        soundDrafts = [:]
        newSoundDrafts = []
        callToneDraft.reset()
        captureImportDraft = nil
    }

    // MARK: - Capture Import Drafts

    @discardableResult
    public func stageLogText(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return false
        }
        guard text.utf8.count <= 8 * 1024 * 1024 else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return false
        }
        let oldBytes: Int
        switch captureImportDraft {
        case .records(let old): oldBytes = old.count
        case .logText(let old): oldBytes = old.utf8.count
        case nil: oldBytes = 0
        }
        guard fitsStagedBudget(replacing: oldBytes, with: text.utf8.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return false
        }
        captureImportDraft = .logText(text)
        errorMessage = nil
        return true
    }

    public func stageRecords(data: Data) {
        let oldBytes: Int
        switch captureImportDraft {
        case .records(let old): oldBytes = old.count
        case .logText(let text): oldBytes = text.utf8.count
        case nil: oldBytes = 0
        }
        guard fitsStagedBudget(replacing: oldBytes, with: data.count) else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
            return
        }
        captureImportDraft = .records(data)
        errorMessage = nil
    }

    public func exportRecords() async throws -> Data {
        try await captureStore.exportRecordsData()
    }

    public func removeCapturedSound(id: String) async {
        await captureStore.remove(id: id)
        await refreshCapturedSounds()
    }

    public func forgetCapturedSounds(bundleID: String) async {
        await captureStore.forget(bundleIDs: [bundleID])
        await refreshCapturedSounds()
    }

    public func markNeedsReconfirm(bundleID: String) async {
        await captureStore.markNeedsReconfirm(bundleIDs: [bundleID])
        await refreshCapturedSounds()
    }

    // MARK: - Live Capture

    /// Starts a real capture session backed by the injected provider.
    /// Without a provider the session is never started and a concrete reason is shown.
    public func startLiveCapture() async {
        refreshAuthorization()

        guard let provider = registry.capture else {
            captureUnavailableReason = registry.captureUnavailableReason
            errorMessage = captureUnavailableReason
            return
        }
        if let reason = provider.unavailableReason {
            captureUnavailableReason = reason
            errorMessage = reason
            return
        }
        guard liveCaptureTask == nil else { return }

        let sessionID = await captureStore.startSession()
        liveSessionID = sessionID
        isCapturing = true
        captureUnavailableReason = nil
        errorMessage = nil
        await refreshCaptureState()

        let store = captureStore
        liveCaptureTask = Task { [weak self] in
            var failure: String?
            do {
                let stream = try await provider.liveLines()
                for await line in stream {
                    if Task.isCancelled { break }
                    _ = await store.ingestLiveLine(line, sessionID: sessionID)
                }
                if !Task.isCancelled {
                    await store.stopSession()
                }
            } catch is CancellationError {
                await store.stopSession()
            } catch {
                failure = MediaErrorText.describe(error)
                await store.failSession(failure ?? "")
            }
            await self?.finishLiveCapture(sessionID: sessionID, failure: failure)
        }
    }

    public func stopLiveCapture() async {
        liveCaptureTask?.cancel()
        liveCaptureTask = nil
        liveSessionID = nil
        isCapturing = false
        await captureStore.stopSession()
        await refreshCapturedSounds()
        await refreshCaptureState()
    }

    private func finishLiveCapture(sessionID: UUID, failure: String?) async {
        // A user-requested stop, or a newer session, already owns this state.
        guard isCapturing, liveSessionID == sessionID else { return }
        liveCaptureTask = nil
        liveSessionID = nil
        isCapturing = false
        if let failure {
            errorMessage = failure
        }
        await refreshCapturedSounds()
        await refreshCaptureState()
    }

    // MARK: - Apply

    /// Submits every staged draft through the engines and reports verified results.
    /// Duplicate submissions are blocked while `isApplying` is true.
    public func apply() async {
        guard !isApplying, hasPendingWork else { return }
        refreshAuthorization()
        guard captureImportDraft != nil || canTouchPrivateTargets else {
            errorMessage = NSLocalizedString("media.authorization.root_missing", comment: "")
            return
        }

        isApplying = true
        defer { isApplying = false }

        let privateWork = hasPrivatePendingWork
        var rootsPrepared = !privateWork
        var steps: [MediaApplyStep] = []

        if privateWork {
            if !canTouchPrivateTargets {
                let reason = NSLocalizedString("media.authorization.root_missing", comment: "")
                steps.append(MediaApplyStep(
                    id: "authorization",
                    title: NSLocalizedString("media.apply.step.authorization", comment: ""),
                    outcome: .failed(reason: reason)
                ))
            } else {
                do {
                    try await registry.prepareRoots()
                    rootsPrepared = true
                } catch {
                    let reason = MediaErrorText.describe(error)
                    steps.append(MediaApplyStep(
                        id: "authorization",
                        title: NSLocalizedString("media.apply.step.authorization", comment: ""),
                        outcome: .failed(reason: reason)
                    ))
                }
            }
        }

        if privateWork && rootsPrepared {
            if let app = selectedApp {
                steps.append(contentsOf: await applySoundDrafts(for: app))
                steps.append(contentsOf: await applyNewSoundDrafts(for: app))
            } else if soundDrafts.values.contains(where: \.hasPendingWork)
                || newSoundDrafts.contains(where: \.hasPendingWork) {
                steps.append(MediaApplyStep(
                    id: "sounds.noApp",
                    title: NSLocalizedString("media.audio.step.app_sounds", comment: ""),
                    outcome: .failed(reason: NSLocalizedString("media.audio.no_app_selected", comment: ""))
                ))
            }
            steps.append(contentsOf: await applyCallToneDraft())
        }

        steps.append(contentsOf: await applyCaptureImportDraft())
        let result = MediaApplyResult(steps: steps)
        lastApplyResult = result

        guard !result.verified else {
            if privateWork && rootsPrepared {
                await scanSelectedApp()
                await inspectCallTones()
            }
            errorMessage = nil
            return
        }

        let reasons = result.failureReasons
        errorMessage = reasons.isEmpty ? nil : reasons.joined(separator: "\n")
    }

    private func applyCaptureImportDraft() async -> [MediaApplyStep] {
        guard let draft = captureImportDraft else { return [] }
        let isLog: Bool
        if case .logText = draft { isLog = true } else { isLog = false }
        let title = NSLocalizedString(
            isLog ? "media.capture.step.import_log" : "media.capture.step.import_records",
            comment: ""
        )

        do {
            let result: CaptureImportResult
            switch draft {
            case .logText(let text):
                result = try await captureStore.importLogText(text)
            case .records(let data):
                result = try await captureStore.importRecordsData(data)
            }
            let live = await captureStore.allSounds()
            let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
            guard result.changedSounds.allSatisfy({ byID[$0.id] == $0 }) else {
                throw MediaAccessError.providerRejected(NSLocalizedString("media.apply.unverified", comment: ""))
            }
            capturedSounds = live
            if captureImportDraft == draft { captureImportDraft = nil }
            return [MediaApplyStep(
                id: isLog ? "capture.import.log" : "capture.import.records",
                title: title,
                outcome: .applied(
                    summary: String(
                        format: NSLocalizedString("media.capture.import_result", comment: ""),
                        result.parsedCount,
                        result.changedCount
                    ),
                    affectedPaths: result.changedSounds.map(\.filename)
                )
            )]
        } catch {
            return [MediaApplyStep(
                id: isLog ? "capture.import.log" : "capture.import.records",
                title: title,
                outcome: .failed(reason: MediaErrorText.describe(error))
            )]
        }
    }

    private func applySoundDrafts(for app: MediaTargetApp) async -> [MediaApplyStep] {
        var steps: [MediaApplyStep] = []
        let pending = soundDrafts.values
            .filter(\.hasPendingWork)
            .sorted { $0.entry.path < $1.entry.path }

        for draft in pending {
            let title = "\(app.name) · \(draft.entry.path)"
            do {
                let selection = try await soundRepository.select(entry: draft.entry, app: app)
                let outcome: MediaApplyOutcome

                switch draft.action {
                case .replace:
                    guard let imported = draft.imported, !imported.isEmpty else {
                        steps.append(
                            MediaApplyStep(
                                id: draft.id,
                                title: title,
                                outcome: .failed(reason: NSLocalizedString("media.audio.missing_import", comment: ""))
                            )
                        )
                        continue
                    }
                    let receipt = try await soundRepository.replaceSound(
                        selection: selection,
                        importedData: imported.data,
                        sourceExtension: imported.fileExtension,
                        app: app
                    )
                    outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)

                case .restore:
                    let receipt = try await soundRepository.restoreSound(selection: selection, app: app)
                    outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)

                case .removeAdded:
                    let receipt = try await soundRepository.removeAddedSound(selection: selection, app: app)
                    outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)

                case .none:
                    outcome = .nothingToApply
                }

                if outcome.isSuccess {
                    soundDrafts[draft.id] = nil
                }
                steps.append(MediaApplyStep(id: draft.id, title: title, outcome: outcome))
            } catch {
                steps.append(
                    MediaApplyStep(
                        id: draft.id,
                        title: title,
                        outcome: .failed(reason: MediaErrorText.describe(error))
                    )
                )
            }
        }

        return steps
    }

    private func applyNewSoundDrafts(for app: MediaTargetApp) async -> [MediaApplyStep] {
        var steps: [MediaApplyStep] = []

        for draft in newSoundDrafts where draft.hasPendingWork {
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = "\(app.name) · \(name)"

            guard let imported = draft.imported, !imported.isEmpty else {
                steps.append(
                    MediaApplyStep(
                        id: draft.id.uuidString,
                        title: title,
                        outcome: .failed(reason: NSLocalizedString("media.audio.missing_import", comment: ""))
                    )
                )
                continue
            }

            do {
                let receipt = try await soundRepository.createNamedSound(
                    name: name,
                    importedData: imported.data,
                    sourceExtension: imported.fileExtension,
                    app: app
                )
                let outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)
                if outcome.isSuccess {
                    newSoundDrafts.removeAll { $0.id == draft.id }
                }
                steps.append(MediaApplyStep(id: draft.id.uuidString, title: title, outcome: outcome))
            } catch {
                steps.append(
                    MediaApplyStep(
                        id: draft.id.uuidString,
                        title: title,
                        outcome: .failed(reason: MediaErrorText.describe(error))
                    )
                )
            }
        }

        return steps
    }

    private func applyCallToneDraft() async -> [MediaApplyStep] {
        guard callToneDraft.hasPendingWork else { return [] }

        var steps: [MediaApplyStep] = []
        let title = NSLocalizedString("media.audio.step.call_tones", comment: "")

        do {
            let root = try registry.requireRoot().callToneRoot()

            switch callToneDraft.mode {
            case .silence:
                let receipt = try await soundRepository.silenceCallTones(
                    in: root,
                    lockAfterSilence: callToneDraft.lockAfterSilence
                )
                let outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)
                if outcome.isSuccess {
                    callToneDraft.mode = .unchanged
                    callToneDraft.lockAfterSilence = false
                }
                steps.append(MediaApplyStep(id: "callTone.silence", title: title, outcome: outcome))

            case .restore:
                let receipt = try await soundRepository.restoreCallTones(in: root)
                let outcome = MediaReceiptSummary.verified(receipt, fileCount: receipt.affectedPaths.count)
                if outcome.isSuccess {
                    callToneDraft.mode = .unchanged
                    callToneDraft.lockAfterSilence = false
                }
                steps.append(MediaApplyStep(id: "callTone.restore", title: title, outcome: outcome))

            case .unchanged:
                break
            }

            if callToneDraft.unlock {
                try await soundRepository.setCallTonesLocked(false, in: root)
                let inspection = try await soundRepository.inspectCallTones(in: root)
                guard !inspection.isLocked else {
                    throw MediaAccessError.providerRejected(NSLocalizedString("media.apply.unverified", comment: ""))
                }
                callToneInspection = inspection
                callToneDraft.unlock = false
                steps.append(
                    MediaApplyStep(
                        id: "callTone.unlock",
                        title: NSLocalizedString("media.audio.step.call_tones_unlock", comment: ""),
                        outcome: .applied(
                            summary: NSLocalizedString("media.audio.call_tones_unlocked", comment: ""),
                            affectedPaths: []
                        )
                    )
                )
            }

            if steps.allSatisfy(\.outcome.isSuccess) {
                callToneDraft.reset()
            }
        } catch {
            steps.append(
                MediaApplyStep(
                    id: "callTone.failed",
                    title: title,
                    outcome: .failed(reason: MediaErrorText.describe(error))
                )
            )
        }

        return steps
    }
}
