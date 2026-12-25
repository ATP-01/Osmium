// SPDX-License-Identifier: GPL-3.0-only
// Real console controller for E3: starts and stops the device console syslog relay,
// feeds every line into the shared capture store, enforces the 8-second connect
// watchdog and reports an honest snapshot of the transport, keep-alive and parser.

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Keeps a capture session alive while the app is briefly backgrounded. The state is
/// reported as-is; no fake "connected" value is ever produced.
public final class ConnectivityBackgroundKeepAlive: CaptureKeepAlive, @unchecked Sendable {
    private let lock = NSLock()
    private var token: UIBackgroundTaskIdentifier?

    public init() {}

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let token else { return false }
        return token != .invalid
    }

    public func start() {
        #if canImport(UIKit)
        DispatchQueue.main.async {
            let created = UIApplication.shared.beginBackgroundTask(withName: "Osmium.ConsoleCapture") { [weak self] in
                self?.stop()
            }
            self.lock.lock()
            let previous = self.token
            self.token = created
            self.lock.unlock()
            if let previous, previous != .invalid {
                UIApplication.shared.endBackgroundTask(previous)
            }
        }
        #endif
    }

    public func stop() {
        #if canImport(UIKit)
        lock.lock()
        let current = token
        token = nil
        lock.unlock()
        if let current, current != .invalid {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(current)
            }
        }
        #endif
    }
}

public actor ConnectivityConsoleController {
    public static let connectTimeout: TimeInterval = 8.0

    private let console: DeviceConsole
    private let captureStore: any CaptureStoreProtocol
    private let keepAlive: ConnectivityBackgroundKeepAlive
    private let sessionLog: ConnectivitySessionLog?

    private var state: ConnectivityConsoleState = .idle
    private var message: String?
    private var pairingPath: String?
    private var targetHosts: [String] = []
    private var ingestedLines = 0
    private var capturedCount = 0
    private var startedAt: Date?
    private var lastLineAt: Date?
    private var sessionID: UUID?
    private var runTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var consumerTask: Task<Void, Never>?

    public init(
        console: DeviceConsole = .shared,
        captureStore: any CaptureStoreProtocol,
        keepAlive: ConnectivityBackgroundKeepAlive = ConnectivityBackgroundKeepAlive(),
        sessionLog: ConnectivitySessionLog? = nil
    ) {
        self.console = console
        self.captureStore = captureStore
        self.keepAlive = keepAlive
        self.sessionLog = sessionLog
    }

    public var isRunning: Bool { state.isRunning }

    public func snapshot() async -> ConnectivityConsoleSnapshot {
        let captured = await captureStore.allSounds().count
        capturedCount = captured
        let pairingPresent = pairingPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        return ConnectivityConsoleSnapshot(
            state: state,
            message: message,
            pairingPathPresent: pairingPresent,
            targetHosts: targetHosts,
            ingestedLines: ingestedLines,
            capturedSounds: captured,
            startedAt: startedAt,
            lastLineAt: lastLineAt,
            keepAliveActive: keepAlive.isActive,
            bonjourServiceID: nil,
            bonjourPort: nil,
            transportAvailable: console.isAvailable,
            activeGeneration: console.currentGeneration,
            rejectedStaleCallbacks: console.rejectedStaleCallbackCount
        )
    }

    /// Starts the syslog relay. Refuses cleanly when the transport is missing or no
    /// pairing file exists; a refusal is never reported as a running session.
    public func start(pairingPath: String, loopbackHost: String = "") async {
        guard runTask == nil else {
            message = NSLocalizedString("diagnostics.console.busy", comment: "")
            return
        }
        guard console.isAvailable else {
            let reason = DeviceConsoleError.unavailable.localizedDescription
            state = .failed(reason)
            message = reason
            await sessionLog?.append(reason, category: "console", level: .failure)
            await sessionLog?.recordAnomaly(.consoleUnavailable, detail: reason)
            return
        }
        guard FileManager.default.fileExists(atPath: pairingPath) else {
            let reason = NSLocalizedString("diagnostics.console.pairing_missing", comment: "")
            state = .failed(reason)
            message = reason
            await sessionLog?.append(reason, category: "console", level: .failure)
            return
        }

        self.pairingPath = pairingPath
        let hosts = LoopbackRoute.candidateHosts(
            userConfigured: loopbackHost.isEmpty ? [] : [loopbackHost]
        )
        targetHosts = hosts
        console.setTargetHosts(hosts)

        let id = await captureStore.startSession()
        sessionID = id
        state = .connecting
        message = nil
        ingestedLines = 0
        startedAt = Date()
        lastLineAt = nil
        keepAlive.start()

        let (stream, continuation) = AsyncStream<String>.makeStream()
        let store = captureStore
        consumerTask = Task { [weak self] in
            for await line in stream {
                guard let self else { break }
                let emitted = await store.ingestLiveLine(line, sessionID: id)
                await self.noteLine(emittedCount: emitted.count)
            }
        }

        let timeout = Self.connectTimeout
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.abortIfStillConnecting(
                sessionID: id,
                reason: String(
                    format: NSLocalizedString("diagnostics.console.connect_timeout", comment: ""),
                    Int(timeout)
                )
            )
        }

        let consoleRef = console
        runTask = Task { [weak self] in
            do {
                try await consoleRef.runSyslog(pairingPath: pairingPath) { line in
                    continuation.yield(line)
                }
                await self?.finish(sessionID: id, continuation: continuation, failure: nil)
            } catch is CancellationError {
                await self?.finish(sessionID: id, continuation: continuation, failure: nil)
            } catch DeviceConsoleError.cancelled {
                await self?.finish(sessionID: id, continuation: continuation, failure: nil)
            } catch {
                await self?.finish(
                    sessionID: id,
                    continuation: continuation,
                    failure: error.localizedDescription
                )
            }
        }
        await sessionLog?.append("Console relay started.", category: "console")
    }

    /// Stops the relay, invalidates the session and flushes what was already parsed.
    public func stop() async {
        guard state.isRunning || runTask != nil else { return }
        state = .stopping
        watchdogTask?.cancel()
        watchdogTask = nil
        console.cancelCurrent()
        let task = runTask
        runTask = nil
        task?.cancel()
        await task?.value
        if sessionID != nil {
            await captureStore.stopSession()
        }
        sessionID = nil
        consumerTask?.cancel()
        consumerTask = nil
        keepAlive.stop()
        console.clearTargetHosts()
        state = .stopped
        message = nil
        await sessionLog?.append("Console relay stopped.", category: "console")
    }

    private func noteLine(emittedCount: Int) {
        ingestedLines += 1
        lastLineAt = Date()
        if emittedCount > 0 {
            capturedCount += emittedCount
        }
        if state == .connecting {
            state = .streaming
            watchdogTask?.cancel()
            watchdogTask = nil
        }
    }

    private func abortIfStillConnecting(sessionID id: UUID, reason: String) async {
        guard sessionID == id, state == .connecting else { return }
        watchdogTask = nil
        console.cancelCurrent()
        runTask?.cancel()
        await captureStore.failSession(reason)
        message = reason
        state = .failed(reason)
        keepAlive.stop()
        await sessionLog?.append(reason, category: "console", level: .failure)
        await sessionLog?.recordAnomaly(.captureTimeout, detail: reason)
    }

    private func finish(
        sessionID id: UUID,
        continuation: AsyncStream<String>.Continuation,
        failure: String?
    ) async {
        continuation.finish()
        guard sessionID == id else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        runTask = nil
        sessionID = nil
        await captureStore.stopSession()
        consumerTask?.cancel()
        consumerTask = nil
        keepAlive.stop()
        console.clearTargetHosts()
        if let failure {
            message = failure
            state = .failed(failure)
            await sessionLog?.append(failure, category: "console", level: .failure)
        } else {
            switch state {
            case .failed:
                break
            default:
                state = .stopped
            }
        }
    }
}
