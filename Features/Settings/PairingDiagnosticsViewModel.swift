import Foundation
import Observation

@MainActor
@Observable
public final class PairingDiagnosticsViewModel {
    private let session: DevicePairingSession
    private let documentsRootURL: URL
    private let runRecoveryScan: @MainActor () async -> Bool

    public private(set) var state: DevicePairingState = .idle
    public private(set) var record: DevicePairingRecord?
    public private(set) var activePIN: String?
    public private(set) var backendAvailable = false
    public private(set) var hasClassicPairing = false
    public private(set) var sessionMessage: String?
    public private(set) var isPairingActionRunning = false

    /// Whether the recovery (journal) scan actually ran in the
    /// last local-check pass. Entry checks skip it, so the page
    /// must not show a green "clean" it never verified.
    public enum RecoveryScanState: Sendable, Equatable {
        case notRun
        case skipped
        case completed
        case failed
    }
    public private(set) var recoveryScanState: RecoveryScanState = .notRun
    public private(set) var documentsWritable: Bool?
    public private(set) var localCheckError: String?
    public private(set) var isChecking = false
    public private(set) var lastCheckDate: Date?

    public var actionMessage: String?
    public var actionError: String?

    public init(
        session: DevicePairingSession,
        documentsRootURL: URL,
        runRecoveryScan: @escaping @MainActor () async -> Bool = { false }
    ) {
        self.session = session
        self.documentsRootURL = documentsRootURL
        self.runRecoveryScan = runRecoveryScan
    }

    public var isPairingActive: Bool {
        switch state {
        case .advertising, .pairing:
            return true
        case .idle, .paired, .failed:
            return false
        }
    }

    public func load() async {
        await session.load()
        await refresh()
    }

    public func refresh() async {
        state = await session.state
        record = await session.record
        activePIN = await session.activePin
        backendAvailable = await session.backendAvailable
        hasClassicPairing = await session.hasClassicPairing
        sessionMessage = await session.lastMessage
    }

    public func beginPairing() async {
        await performPairingAction {
            await self.session.beginPairing()
            let state = await self.session.state
            if case .failed(let message) = state {
                throw DeviceConsoleError.failed(message)
            }
        }
    }

    public func cancelPairing() async {
        await performPairingAction(successKey: "diagnostics.pairing_cancelled") {
            await self.session.cancelPairing()
        }
    }

    public func forgetPairing() async {
        guard !isPairingActive else { return }
        await performPairingAction(successKey: "diagnostics.pairing_forgotten") {
            await self.session.forgetPairing()
            guard await self.session.currentPairingPath() == nil else {
                throw DeviceConsoleError.failed("Local pairing data could not be removed.")
            }
        }
    }

    public func importClassicPairing(from url: URL) async {
        guard !isPairingActive else { return }
        await performPairingAction(successKey: "diagnostics.classic_imported") {
            try await self.session.importClassicPairing(from: url)
            guard let path = await self.session.currentPairingPath() else {
                throw DeviceConsoleError.pairingFileInvalid("The imported pairing file could not be reread.")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let root = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard let dictionary = root as? [String: Any],
                  let hostID = dictionary["HostID"] as? String, !hostID.isEmpty,
                  dictionary["HostCertificate"] != nil,
                  dictionary["RootCertificate"] != nil
            else {
                throw DeviceConsoleError.pairingFileInvalid("The imported pairing file failed independent reread validation.")
            }
        }
    }

    public func removeClassicPairing() async {
        guard !isPairingActive else { return }
        await performPairingAction(successKey: "diagnostics.classic_removed") {
            await self.session.removeClassicPairing()
            let classicRemains = await self.session.hasClassicPairing
            guard !classicRemains else {
                throw DeviceConsoleError.failed("The classic pairing file could not be removed.")
            }
        }
    }

    public func notePINCopied() {
        actionError = nil
        actionMessage = NSLocalizedString("diagnostics.pin_copied", comment: "")
    }

    public func runLocalChecks(includeRecoveryScan: Bool = true) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        localCheckError = nil

        let fm = FileManager.default
        let probeURL = documentsRootURL.appendingPathComponent(".osmium-diagnostics-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: documentsRootURL, withIntermediateDirectories: true)
            let payload = Data(UUID().uuidString.utf8)
            try payload.write(to: probeURL, options: .atomic)
            defer { try? fm.removeItem(at: probeURL) }
            let reread = try Data(contentsOf: probeURL, options: .uncached)
            documentsWritable = reread == payload
            if documentsWritable == false {
                localCheckError = NSLocalizedString("diagnostics.local_reread_mismatch", comment: "")
            }
        } catch {
            documentsWritable = false
            localCheckError = error.localizedDescription
        }
        if includeRecoveryScan {
            // Only a scan that really completed may read clean;
            // a swallowed failure is a failed check, not success.
            recoveryScanState = await runRecoveryScan()
                ? .completed : .failed
            if recoveryScanState == .failed, localCheckError == nil {
                localCheckError = NSLocalizedString(
                    "diagnostics.recovery_scan_failed", comment: "")
            }
        } else if recoveryScanState != .completed {
            recoveryScanState = .skipped
        }
        lastCheckDate = Date()
    }

    private func performPairingAction(successKey: String? = nil, action: @MainActor () async throws -> Void) async {
        guard !isPairingActionRunning else { return }
        isPairingActionRunning = true
        defer { isPairingActionRunning = false }
        actionMessage = nil
        actionError = nil
        do {
            try await action()
            await refresh()
            if let successKey {
                actionMessage = NSLocalizedString(successKey, comment: "")
            }
        } catch {
            await refresh()
            // The session already surfaces this failure via state/sessionMessage;
            // do not duplicate it as a second identical error line.
            if error.localizedDescription != sessionMessage {
                actionError = error.localizedDescription
            }
        }
    }
}
