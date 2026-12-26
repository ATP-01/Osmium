import SwiftUI
import UIKit

/// Action feedback shared by the console and quick-check sections, so a
/// failed Start (or check run) is never silent on the page where it ran.
struct ConnectivityActionFeedback: View {
    let model: ConnectivityDiagnosticsViewModel

    var body: some View {
        if let error = model.actionError {
            Text(error)
                .font(.footnote)
                .foregroundStyle(.red)
                .accessibilityIdentifier("diagnostics.actionError")
        }
        if let message = model.actionMessage {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.green)
                .accessibilityIdentifier("diagnostics.actionMessage")
        }
    }
}

struct ConnectivityConsoleSection: View {
    let model: ConnectivityDiagnosticsViewModel

    var body: some View {
        Section {
            LabeledContent("diagnostics.console.transport") {
                Text(model.consoleSnapshot.transportAvailable
                     ? NSLocalizedString("system_access.status.ready", comment: "")
                     : NSLocalizedString("diagnostics.status.unavailable", comment: ""))
                    .foregroundStyle(model.consoleSnapshot.transportAvailable ? Color.green : Color.secondary)
            }
            LabeledContent("diagnostics.console.state", value: consoleStateText(model.consoleSnapshot.state))
            LabeledContent("diagnostics.console.pairing_file") {
                Text(model.consoleSnapshot.pairingPathPresent
                     ? NSLocalizedString("diagnostics.status.passed", comment: "")
                     : NSLocalizedString("diagnostics.status.failed", comment: ""))
            }
            LabeledContent("diagnostics.console.lines", value: "\(model.consoleSnapshot.ingestedLines)")
            LabeledContent("diagnostics.console.captured", value: "\(model.consoleSnapshot.capturedSounds)")
            LabeledContent("diagnostics.console.generation", value: "\(model.consoleSnapshot.activeGeneration)")
            if !model.consoleSnapshot.targetHosts.isEmpty {
                LabeledContent("diagnostics.console.targets", value: model.consoleSnapshot.targetHosts.joined(separator: ", "))
            }
            if let message = model.consoleSnapshot.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            ConnectivityActionFeedback(model: model)
            if model.consoleSnapshot.state.isRunning {
                Button("diagnostics.console.stop", role: .destructive) {
                    Task { await model.stopConsole() }
                }
                .accessibilityIdentifier("diagnostics.stopConsole")
            } else {
                Button("diagnostics.console.start") {
                    Task { await model.startConsole() }
                }
                .disabled(model.consoleSnapshot.state == .stopping)
                .accessibilityIdentifier("diagnostics.startConsole")
            }
        } header: {
            Text("diagnostics.console.section")
        } footer: {
            Text("diagnostics.console.footer")
        }
    }
}

struct ConnectivityQuickChecksSection: View {
    let model: ConnectivityDiagnosticsViewModel

    var body: some View {
        Section {
            if model.isRunningAllChecks {
                Button("diagnostics.action.cancel", role: .cancel) {
                    model.cancelChecks()
                }
            } else {
                Button("diagnostics.check.run_all") {
                    model.runAllChecks()
                }
                .disabled(!model.runningCheckIDs.isEmpty)
                .accessibilityIdentifier("diagnostics.runAllChecks")
            }
            ConnectivityActionFeedback(model: model)
            ForEach(ConnectivityCheckID.allCases) { id in
                let item = model.check(for: id)
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(NSLocalizedString(id.titleKey, comment: "")) {
                        Text(checkStateText(item.state))
                            .foregroundStyle(checkStateColor(item.state))
                    }
                    if let phaseKey = item.phaseKey {
                        Text(NSLocalizedString(phaseKey, comment: ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let phaseDetail = item.phaseDetail {
                        Text(phaseDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let message = item.message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(item.state == .failed ? Color.red : Color.secondary)
                    }
                    if let errorCode = item.errorCode {
                        Text(errorCode)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if !item.evidence.isEmpty {
                        Text(item.evidence.joined(separator: " · "))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let adviceKey = item.adviceKey, item.state == .failed || item.state == .unavailable {
                        Text(NSLocalizedString(adviceKey, comment: ""))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if let duration = item.duration {
                            Text(String(format: "%.2fs", duration))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("diagnostics.check.retry") {
                            Task { await model.runCheck(id) }
                        }
                        .disabled(model.isRunningAllChecks || model.runningCheckIDs.contains(id))
                        .font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("diagnostics.check.section")
        } footer: {
            Text("diagnostics.check.footer")
        }
    }
}

struct AdvancedConnectivityDiagnosticsView: View {
    @Bindable private var model: ConnectivityDiagnosticsViewModel
    @State private var showClearLogConfirmation = false

    init(model: ConnectivityDiagnosticsViewModel) {
        self.model = model
    }

    var body: some View {
        Form {
            configurationSection
            probeMatrixSection
            cardProbeSection
            logSection
        }
        .navigationTitle("diagnostics.advanced.title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasModifiedConfiguration {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        model.applyConfiguration()
                    }
                    .disabled(!model.canApplyConfiguration)
                    .accessibilityIdentifier("diagnostics.applyConfiguration")
                }
            }
        }
        .task { await model.refresh() }
        .confirmationDialog(
            "diagnostics.log.confirm_clear",
            isPresented: $showClearLogConfirmation,
            titleVisibility: .visible
        ) {
            Button("diagnostics.log.clear", role: .destructive) {
                Task { await model.clearLog() }
            }
            Button("common.cancel", role: .cancel) {}
        }
    }

    private var configurationSection: some View {
        Section {
            TextField("diagnostics.config.loopback", text: $model.draftConfiguration.loopbackHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("diagnostics.config.custom_host", text: $model.draftConfiguration.customTCPHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("diagnostics.config.custom_port", value: $model.draftConfiguration.customTCPPort, format: .number)
                .keyboardType(.numberPad)
            TextField("diagnostics.config.gateway", text: $model.draftConfiguration.gatewayHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("diagnostics.config.socks_port", value: $model.draftConfiguration.localSocksPort, format: .number)
                .keyboardType(.numberPad)
            TextField("diagnostics.config.http_port", value: $model.draftConfiguration.localHTTPProxyPort, format: .number)
                .keyboardType(.numberPad)
            if let error = model.configurationError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if model.didVerifyConfiguration {
                Text("diagnostics.config.verified")
                    .foregroundStyle(.green)
            }
            if model.hasModifiedConfiguration {
                Button("common.revert", role: .destructive) {
                    model.discardConfiguration()
                }
                .disabled(model.isApplyingConfiguration)
            }
        } header: {
            Text("diagnostics.config.section")
        } footer: {
            Text("diagnostics.config.footer")
        }
        .disabled(model.isApplyingConfiguration || model.isRunningAllProbes)
    }

    // Flat sections: a Section nested inside a Section in a Form
    // is undefined SwiftUI layout and a crash suspect on device.
    @ViewBuilder
    private var probeMatrixSection: some View {
        Section {
            if model.isRunningAllProbes {
                Button("diagnostics.action.cancel", role: .cancel) {
                    model.cancelProbes()
                }
            } else {
                Button("diagnostics.probe.run_all") {
                    model.runAllProbes()
                }
                .disabled(!model.runningProbeIDs.isEmpty || model.hasModifiedConfiguration)
                .accessibilityIdentifier("diagnostics.runAllProbes")
            }
        } header: {
            Text("diagnostics.probe.section")
        } footer: {
            Text("diagnostics.probe.footer")
        }
        ForEach(ConnectivityProbeCategory.allCases) { category in
            Section(NSLocalizedString(category.titleKey, comment: "")) {
                ForEach(model.matrix.descriptors(in: category)) { descriptor in
                    probeRow(descriptor)
                }
            }
        }
    }

    private func probeRow(_ descriptor: ConnectivityProbeDescriptor) -> some View {
        let outcome = model.probe(for: descriptor)
        return VStack(alignment: .leading, spacing: 6) {
            Text(NSLocalizedString(descriptor.titleKey, comment: ""))
            Text(descriptor.target)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let noteKey = descriptor.noteKey {
                Text(NSLocalizedString(noteKey, comment: ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text(probeStateText(outcome.state))
                    .foregroundStyle(probeStateColor(outcome.state))
                if let elapsed = outcome.elapsed {
                    Text(String(format: "%.2fs", elapsed))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.runningProbeIDs.contains(descriptor.id) {
                    Button("diagnostics.action.cancel", role: .cancel) {
                        model.cancelProbe(descriptor)
                    }
                } else {
                    Button("diagnostics.probe.run") {
                        model.startProbe(descriptor)
                    }
                    .disabled(
                        model.isRunningAllProbes
                            || model.hasModifiedConfiguration
                            || !model.isRunnable(descriptor)
                    )
                    .accessibilityIdentifier("diagnostics.probe.run.\(descriptor.id)")
                }
            }
            if let detail = outcome.detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(outcome.state == .unreachable ? Color.red : Color.secondary)
            }
            if let errorCode = outcome.errorCode {
                Text(errorCode)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            cleanupText(outcome.cleanup)
        }
        .padding(.vertical, 4)
    }

    private var cardProbeSection: some View {
        Section {
            if let result = model.cardProbe {
                LabeledContent("diagnostics.card_probe.state", value: probeStateText(result.state))
                if let detail = result.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                cleanupText(result.cleanup)
            }
            Button("diagnostics.card_probe.run") {
                Task { await model.runCardProbe() }
            }
            .disabled(model.cardProbe?.state == .running)
        } header: {
            Text("diagnostics.card_probe.section")
        } footer: {
            Text("diagnostics.card_probe.footer")
        }
    }

    private var logSection: some View {
        Section {
            LabeledContent("diagnostics.log.entries", value: "\(model.logEntryCount)")
            if model.hasUnseenAnomalyReport, let report = model.anomalyReport {
                Text(String(format: NSLocalizedString("diagnostics.anomaly.pending", comment: ""), report.records.count))
                    .foregroundStyle(.orange)
                Button("diagnostics.anomaly.mark_seen") {
                    Task { await model.markAnomalyReportSeen() }
                }
            }
            HStack {
                Button("diagnostics.log.copy") {
                    UIPasteboard.general.string = model.fullLogText
                    model.actionError = UIPasteboard.general.string == model.fullLogText
                        ? nil
                        : NSLocalizedString("diagnostics.log.copy_failed", comment: "")
                    if model.actionError == nil {
                        model.actionMessage = NSLocalizedString("diagnostics.log.copied", comment: "")
                    }
                }
                .disabled(model.fullLogText.isEmpty)
                ShareLink("diagnostics.log.share", item: model.fullLogText)
                    .disabled(model.fullLogText.isEmpty)
                Button("diagnostics.log.clear", role: .destructive) {
                    showClearLogConfirmation = true
                }
                .disabled(model.logEntryCount == 0)
            }
            if let message = model.actionMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
            if let error = model.actionError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if model.isLogDisplayTruncated {
                Text("diagnostics.log.display_truncated")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("diagnostics.logTruncated")
            }
            if !model.logText.isEmpty {
                Text(model.logText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                Text("diagnostics.log.empty")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("diagnostics.log.section")
        } footer: {
            Text("diagnostics.log.footer")
        }
    }

    @ViewBuilder
    private func cleanupText(_ cleanup: ConnectivityCleanupState) -> some View {
        switch cleanup {
        case .notRequired:
            EmptyView()
        case .pending:
            Text("diagnostics.cleanup.pending")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .completed(let detail):
            Text(detail ?? NSLocalizedString("diagnostics.cleanup.completed", comment: ""))
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let detail):
            Text(detail)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

private func checkStateText(_ state: ConnectivityCheckState) -> String {
    NSLocalizedString("diagnostics.state.\(state.rawValue)", comment: "")
}

private func probeStateText(_ state: ConnectivityProbeState) -> String {
    NSLocalizedString("diagnostics.state.\(state.rawValue)", comment: "")
}

private func checkStateColor(_ state: ConnectivityCheckState) -> Color {
    switch state {
    case .passed: return .green
    case .failed: return .red
    case .running: return .accentColor
    case .pending, .unavailable, .cancelled: return .secondary
    }
}

private func probeStateColor(_ state: ConnectivityProbeState) -> Color {
    switch state {
    case .reached: return .green
    case .unreachable: return .red
    case .running: return .accentColor
    case .pending, .unavailable, .noResult, .cancelled: return .secondary
    }
}

private func consoleStateText(_ state: ConnectivityConsoleState) -> String {
    switch state {
    case .failed(let reason): return reason
    default: return NSLocalizedString("diagnostics.console.state.\(state.rawValue)", comment: "")
    }
}

private extension ConnectivityConsoleState {
    var rawValue: String {
        switch self {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .streaming: return "streaming"
        case .stopping: return "stopping"
        case .stopped: return "stopped"
        case .failed: return "failed"
        }
    }
}
