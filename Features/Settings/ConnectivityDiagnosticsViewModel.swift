import Foundation
import Observation

@MainActor
@Observable
final class ConnectivityDiagnosticsViewModel {
    private let engine: ConnectivityDiagnosticsEngine
    private let consoleController: ConnectivityConsoleController
    private let sessionLog: ConnectivitySessionLog
    private let pairingSession: DevicePairingSession
    private let defaults: UserDefaults
    private let configurationKey: String

    private var didLoad = false
    private var checksTask: Task<Void, Never>?
    private var probesTask: Task<Void, Never>?
    private var probeTasks: [String: Task<Void, Never>] = [:]

    private(set) var checks: [ConnectivityCheckID: ConnectivityCheckItem] = [:]
    private(set) var runningCheckIDs: Set<ConnectivityCheckID> = []
    private(set) var probeOutcomes: [String: ConnectivityProbeOutcome] = [:]
    private(set) var runningProbeIDs: Set<String> = []
    private(set) var matrix = ConnectivityProbeCatalog.matrix(configuration: .empty)
    private(set) var cardProbe: ConnectivityProbeOutcome?

    var storedConfiguration = ConnectivityProbeConfiguration.empty
    var draftConfiguration = ConnectivityProbeConfiguration.empty {
        didSet { didVerifyConfiguration = false }
    }
    private(set) var isApplyingConfiguration = false
    private(set) var configurationError: String?
    private(set) var didVerifyConfiguration = false

    private(set) var consoleSnapshot = ConnectivityConsoleSnapshot()
    /// Display-capped tail (rendering only).
    private(set) var logText = ""
    /// Full log for copy/share: export must never silently carry
    /// the display truncation.
    private(set) var fullLogText = ""
    /// Single display cap shared by model and view.
    static let logDisplayCap = 4_000
    var isLogDisplayTruncated: Bool { fullLogText.count > logText.count }
    private(set) var logEntryCount = 0
    private(set) var hasUnseenAnomalyReport = false
    private(set) var anomalyReport: ConnectivityAnomalyReport?

    var actionMessage: String?
    var actionError: String?

    init(
        engine: ConnectivityDiagnosticsEngine,
        consoleController: ConnectivityConsoleController,
        sessionLog: ConnectivitySessionLog,
        pairingSession: DevicePairingSession,
        defaults: UserDefaults = .standard,
        configurationKey: String = "Osmium.Connectivity.ProbeConfiguration"
    ) {
        self.engine = engine
        self.consoleController = consoleController
        self.sessionLog = sessionLog
        self.pairingSession = pairingSession
        self.defaults = defaults
        self.configurationKey = configurationKey
    }

    var isRunningAllChecks: Bool { checksTask != nil }
    var isRunningAllProbes: Bool { probesTask != nil }
    var hasModifiedConfiguration: Bool { draftConfiguration != storedConfiguration }
    var canApplyConfiguration: Bool {
        hasModifiedConfiguration && !isApplyingConfiguration && !isRunningAllProbes && runningProbeIDs.isEmpty
    }

    func load() async {
        if didLoad {
            await refresh()
            return
        }
        didLoad = true
        let shouldRestoreDraft = draftConfiguration == storedConfiguration
        do {
            let current = try readConfiguration()
            storedConfiguration = current
            if shouldRestoreDraft { draftConfiguration = current }
            configurationError = nil
            rebuildMatrix()
        } catch {
            configurationError = error.localizedDescription
        }
        checks = Dictionary(uniqueKeysWithValues: ConnectivityCheckID.allCases.map {
            ($0, ConnectivityCheckItem(id: $0))
        })
        await refresh()
    }

    func applyConfiguration() {
        guard canApplyConfiguration else { return }
        isApplyingConfiguration = true
        defer { isApplyingConfiguration = false }
        configurationError = nil
        didVerifyConfiguration = false

        let target = draftConfiguration
        if let validation = target.validationMessage() {
            configurationError = validation
            return
        }
        do {
            let data = try JSONEncoder().encode(target)
            defaults.set(data, forKey: configurationKey)
            guard let rereadData = defaults.data(forKey: configurationKey) else {
                throw ConnectivityDiagnosticsError.configurationRereadFailed
            }
            let reread = try JSONDecoder().decode(ConnectivityProbeConfiguration.self, from: rereadData)
            guard reread == target else {
                throw ConnectivityDiagnosticsError.configurationRereadFailed
            }
            storedConfiguration = reread
            draftConfiguration = reread
            didVerifyConfiguration = true
            rebuildMatrix()
        } catch {
            configurationError = error.localizedDescription
        }
    }

    func discardConfiguration() {
        guard !isApplyingConfiguration else { return }
        draftConfiguration = storedConfiguration
        configurationError = nil
        didVerifyConfiguration = false
    }

    func check(for id: ConnectivityCheckID) -> ConnectivityCheckItem {
        checks[id] ?? ConnectivityCheckItem(id: id)
    }

    func probe(for descriptor: ConnectivityProbeDescriptor) -> ConnectivityProbeOutcome {
        probeOutcomes[descriptor.id] ?? ConnectivityProbeOutcome(id: descriptor.id)
    }

    func isRunnable(_ descriptor: ConnectivityProbeDescriptor) -> Bool {
        matrix.runnableIDs(configuration: storedConfiguration).contains(descriptor.id)
    }

    private func unavailableOutcome(for descriptor: ConnectivityProbeDescriptor) -> ConnectivityProbeOutcome {
        ConnectivityProbeOutcome(
            id: descriptor.id,
            state: .unavailable,
            detail: descriptor.category == .mach
                ? String(
                    format: NSLocalizedString("diagnostics.probe.mach.unavailable_detail", comment: ""),
                    descriptor.target
                  )
                : NSLocalizedString("diagnostics.probe.unavailable_detail", comment: "")
        )
    }

    func runCheck(_ id: ConnectivityCheckID) async {
        guard !isRunningAllChecks, !runningCheckIDs.contains(id) else { return }
        actionError = nil
        runningCheckIDs.insert(id)
        checks[id] = ConnectivityCheckItem(id: id, state: .running, startedAt: Date())
        let result = await engine.runCheck(id)
        checks[id] = result
        runningCheckIDs.remove(id)
        await refreshLog()
    }

    func runAllChecks() {
        guard checksTask == nil else { return }
        actionMessage = nil
        actionError = nil
        checksTask = Task { @MainActor in
            for id in ConnectivityCheckID.allCases {
                if Task.isCancelled { break }
                self.runningCheckIDs.insert(id)
                self.checks[id] = ConnectivityCheckItem(id: id, state: .running, startedAt: Date())
                let result = await self.engine.runCheck(id)
                self.checks[id] = result
                self.runningCheckIDs.remove(id)
            }
            if Task.isCancelled {
                for id in ConnectivityCheckID.allCases where self.check(for: id).state == .pending {
                    self.checks[id] = ConnectivityCheckItem(id: id, state: .cancelled)
                }
            }
            await self.refreshLog()
            self.checksTask = nil
        }
    }

    func cancelChecks() {
        checksTask?.cancel()
    }

    func runProbe(_ descriptor: ConnectivityProbeDescriptor) async {
        guard isRunnable(descriptor) else {
            probeOutcomes[descriptor.id] = unavailableOutcome(for: descriptor)
            return
        }
        guard !isRunningAllProbes, !runningProbeIDs.contains(descriptor.id) else { return }
        actionError = nil
        runningProbeIDs.insert(descriptor.id)
        probeOutcomes[descriptor.id] = ConnectivityProbeOutcome(
            id: descriptor.id,
            state: .running,
            startedAt: Date()
        )
        let result = await engine.runProbe(descriptor: descriptor, configuration: storedConfiguration)
        probeOutcomes[descriptor.id] = result
        runningProbeIDs.remove(descriptor.id)
        await refreshLog()
    }

    func startProbe(_ descriptor: ConnectivityProbeDescriptor) {
        guard probesTask == nil, probeTasks[descriptor.id] == nil else { return }
        probeTasks[descriptor.id] = Task { @MainActor in
            await self.runProbe(descriptor)
            self.probeTasks[descriptor.id] = nil
        }
    }

    func cancelProbe(_ descriptor: ConnectivityProbeDescriptor) {
        probeTasks[descriptor.id]?.cancel()
    }

    func runAllProbes() {
        guard probesTask == nil, runningProbeIDs.isEmpty else { return }
        actionMessage = nil
        actionError = nil
        rebuildMatrix()
        probesTask = Task { @MainActor in
            // Unavailable rows (Mach probes, unconfigured targets) are
            // marked, never executed.
            for descriptor in self.matrix.descriptors where !self.isRunnable(descriptor) {
                self.probeOutcomes[descriptor.id] = self.unavailableOutcome(for: descriptor)
            }
            for descriptor in self.matrix.descriptors where self.isRunnable(descriptor) {
                if Task.isCancelled { break }
                self.runningProbeIDs.insert(descriptor.id)
                self.probeOutcomes[descriptor.id] = ConnectivityProbeOutcome(
                    id: descriptor.id,
                    state: .running,
                    startedAt: Date()
                )
                let result = await self.engine.runProbe(
                    descriptor: descriptor,
                    configuration: self.storedConfiguration
                )
                self.probeOutcomes[descriptor.id] = result
                self.runningProbeIDs.remove(descriptor.id)
            }
            if Task.isCancelled {
                for descriptor in self.matrix.descriptors where self.probe(for: descriptor).state == .pending {
                    self.probeOutcomes[descriptor.id] = ConnectivityProbeOutcome(
                        id: descriptor.id,
                        state: .cancelled
                    )
                }
            }
            await self.refreshLog()
            self.probesTask = nil
        }
    }

    func cancelProbes() {
        probesTask?.cancel()
    }

    func runCardProbe() async {
        guard cardProbe?.state != .running else { return }
        actionError = nil
        cardProbe = ConnectivityProbeOutcome(id: "card.probe", state: .running, startedAt: Date())
        cardProbe = await engine.runCardProbe()
        await refreshLog()
    }

    func startConsole() async {
        guard !consoleSnapshot.state.isRunning else { return }
        actionMessage = nil
        actionError = nil
        guard let pairingPath = await pairingSession.currentPairingPath() else {
            actionError = NSLocalizedString("diagnostics.console.pairing_missing", comment: "")
            return
        }
        await consoleController.start(
            pairingPath: pairingPath,
            loopbackHost: storedConfiguration.trimmedLoopbackHost
        )
        await refreshConsole()
        if case .failed(let reason) = consoleSnapshot.state {
            actionError = reason
        } else {
            actionMessage = NSLocalizedString("diagnostics.console.connecting", comment: "")
        }
    }

    func stopConsole() async {
        actionMessage = nil
        actionError = nil
        await consoleController.stop()
        await refreshConsole()
        actionMessage = NSLocalizedString("diagnostics.console.stopped", comment: "")
    }

    func refreshConsole() async {
        consoleSnapshot = await consoleController.snapshot()
    }

    func refreshLog() async {
        logEntryCount = await sessionLog.entryCount()
        // Cap what the page renders; keep the full text for
        // copy/share so export is never silently truncated. The
        // store itself is capped (1,200 lines / 512 KB).
        fullLogText = await sessionLog.plainText()
        logText = String(fullLogText.suffix(Self.logDisplayCap))
        hasUnseenAnomalyReport = await sessionLog.hasUnseenAnomalyReport()
        anomalyReport = await sessionLog.anomalyReport()
    }

    func refresh() async {
        await refreshConsole()
        await refreshLog()
    }

    func clearLog() async {
        actionMessage = nil
        actionError = nil
        do {
            try await sessionLog.clear()
        } catch {
            actionError = error.localizedDescription
        }
        await refreshLog()
        if actionError == nil {
            if logEntryCount == 0 {
                actionMessage = NSLocalizedString("diagnostics.log.cleared", comment: "")
            } else {
                actionError = NSLocalizedString("diagnostics.log.clear_failed", comment: "")
            }
        }
    }

    func markAnomalyReportSeen() async {
        do {
            try await sessionLog.markAnomalyReportSeen()
        } catch {
            actionError = error.localizedDescription
        }
        await refreshLog()
    }

    private func rebuildMatrix() {
        matrix = ConnectivityProbeCatalog.matrix(configuration: storedConfiguration)
        probeOutcomes = Dictionary(uniqueKeysWithValues: matrix.descriptors.map { descriptor in
            (
                descriptor.id,
                isRunnable(descriptor)
                    ? ConnectivityProbeOutcome(id: descriptor.id)
                    : unavailableOutcome(for: descriptor)
            )
        })
    }

    private func readConfiguration() throws -> ConnectivityProbeConfiguration {
        guard let data = defaults.data(forKey: configurationKey) else { return .empty }
        return try JSONDecoder().decode(ConnectivityProbeConfiguration.self, from: data)
    }
}

private enum ConnectivityDiagnosticsError: LocalizedError {
    case configurationRereadFailed

    var errorDescription: String? {
        NSLocalizedString("diagnostics.config.reread_failed", comment: "")
    }
}
