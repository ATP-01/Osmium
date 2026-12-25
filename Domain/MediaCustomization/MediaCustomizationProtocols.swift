// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation

public protocol SoundCodecProtocol: Sendable {
    func inspect(_ data: Data, fileExtension: String, maxDuration: Double?) throws -> AudioStreamInfo
    func peakAmplitude(of data: Data, fileExtension: String) throws -> Float
    func isSilent(_ data: Data, fileExtension: String, threshold: Float) throws -> Bool
    func transcodeReplacement(
        _ imported: Data,
        sourceExtension: String,
        matching original: Data,
        targetExtension: String
    ) throws -> Data
    func transcodeNamedReplacement(
        _ imported: Data,
        sourceExtension: String,
        targetExtension: String
    ) throws -> Data
    func generateSilence(like original: Data, fileExtension: String) throws -> Data
}

public protocol SoundRepositoryProtocol: Sendable {
    func scan(app: MediaTargetApp) async throws -> AppSoundScanResult
    func select(entry: AppSoundEntry, app: MediaTargetApp) async throws -> AppSoundSelection
    func createNamedSound(
        name: String,
        importedData: Data,
        sourceExtension: String,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt
    func replaceSound(
        selection: AppSoundSelection,
        importedData: Data,
        sourceExtension: String,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt
    func restoreSound(
        selection: AppSoundSelection,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt
    func removeAddedSound(
        selection: AppSoundSelection,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt

    func inspectCallTones(in authorizedRoot: MediaAuthorizedRoot) async throws -> CallToneInspection
    func silenceCallTones(
        in authorizedRoot: MediaAuthorizedRoot,
        lockAfterSilence: Bool
    ) async throws -> MediaTransactionReceipt
    func restoreCallTones(in authorizedRoot: MediaAuthorizedRoot) async throws -> MediaTransactionReceipt
    func setCallTonesLocked(_ locked: Bool, in authorizedRoot: MediaAuthorizedRoot) async throws
}

public protocol CaptureStoreProtocol: Sendable {
    func state() async -> CaptureSessionState
    @discardableResult
    func startSession() async -> UUID
    func stopSession() async
    func failSession(_ message: String) async
    @discardableResult
    func ingestLiveLine(_ line: String, sessionID: UUID) async -> [CapturedNotificationSound]
    @discardableResult
    func ingestLiveChunk(_ chunk: String, sessionID: UUID) async -> [CapturedNotificationSound]
    func importLogText(_ text: String) async throws -> CaptureImportResult
    func importRecordsData(_ data: Data) async throws -> CaptureImportResult
    func exportRecordsData() async throws -> Data
    @discardableResult
    func record(_ incoming: [CapturedNotificationSound]) async -> [CapturedNotificationSound]
    func allSounds() async -> [CapturedNotificationSound]
    func sounds(for bundleID: String) async -> [CapturedNotificationSound]
    func observedBundleIDs() async -> Set<String>
    func remove(id: String) async
    func markNeedsReconfirm(bundleIDs: Set<String>) async
    func forget(bundleIDs: Set<String>) async
    func events() -> AsyncStream<CapturedSoundEvent>
}

public protocol LaunchArtworkEngineProtocol: Sendable {
    func inspect(app: LaunchArtworkApp) async throws -> LaunchArtworkState
    func exportCurrentImage(for app: LaunchArtworkApp) async throws -> Data
    func apply(photoData: Data, to app: LaunchArtworkApp) async throws -> LaunchArtworkCommitResult
    func restore(app: LaunchArtworkApp) async throws -> LaunchArtworkCommitResult
}

public protocol PasscodeKeypadEngineProtocol: Sendable {
    func inspect() async throws -> PasscodeKeypadSnapshot
    func apply(digits: [Data]) async throws -> PasscodeKeypadReport
    func restore() async throws -> PasscodeKeypadReport
}

public protocol DialerKeypadEngineProtocol: Sendable {
    func loadKeys(
        in phoneContainer: MediaAuthorizedRoot,
        appearance: DialerAppearanceStyle,
        size: DialerKeySize,
        customSize: CGSize?
    ) async throws -> [DialerKeyItem]
    func importThemeDirectory(
        _ directoryURL: URL,
        appearance: DialerAppearanceStyle
    ) async throws -> [DialerKeyItem]
    func apply(
        keys: [DialerKeyItem],
        in phoneContainer: MediaAuthorizedRoot,
        size: DialerKeySize,
        customSize: CGSize?,
        circleMask: Bool
    ) async throws -> DialerCommitReport
    func restore(in phoneContainer: MediaAuthorizedRoot) async throws -> DialerCommitReport
}
