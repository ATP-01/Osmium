// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (NotificationSoundCaptureModel.swift) for Osmium.

import Foundation

/// Serial parsing and 0.5s coalesced persistence sink for raw syslog lines.
/// Guards every ingested line against an active session token so late callbacks
/// arriving after `invalidate(token:)` or `end(token:)` are dropped immediately.
public final class CaptureSink: @unchecked Sendable {
    private let queue = DispatchQueue(label: "me.atp12138.osmium.capture.parse")
    private let gateLock = NSLock()

    private let store: CapturedSoundStore
    private let parser: NotificationSoundLogParser
    private let flushInterval: TimeInterval

    private var activeToken: UUID?
    private var _rejectedLateLineCount: Int = 0
    private var pending: [CapturedNotificationSound] = []
    private var timer: DispatchSourceTimer?
    private var onUpdate: (@Sendable ([CapturedNotificationSound]) -> Void)?
    private var onFirstLine: (@Sendable () -> Void)?
    private var sawLine = false

    public init(
        store: CapturedSoundStore,
        parser: NotificationSoundLogParser = NotificationSoundLogParser(),
        flushInterval: TimeInterval = 0.5
    ) {
        self.store = store
        self.parser = parser
        self.flushInterval = max(0.05, flushInterval)
    }

    public var rejectedLateLineCount: Int {
        gateLock.lock()
        defer { gateLock.unlock() }
        return _rejectedLateLineCount
    }

    public func begin(
        token: UUID,
        onFirstLine: @escaping @Sendable () -> Void,
        onUpdate: @escaping @Sendable ([CapturedNotificationSound]) -> Void
    ) {
        gateLock.lock()
        activeToken = token
        gateLock.unlock()

        queue.async {
            self.onFirstLine = onFirstLine
            self.onUpdate = onUpdate
            self.sawLine = false
            self.timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.flushInterval, repeating: self.flushInterval)
            timer.setEventHandler { [weak self] in
                self?.flush(for: token)
            }
            timer.resume()
            self.timer = timer
        }
    }

    /// Synchronously invalidates `token` so any in-flight or delayed callback from
    /// another thread is rejected immediately, before the serial queue drains.
    public func invalidate(token: UUID) {
        gateLock.lock()
        if activeToken == token {
            activeToken = nil
        }
        gateLock.unlock()
    }

    @discardableResult
    public func ingest(_ line: String, token: UUID) -> Bool {
        gateLock.lock()
        let accepted = (activeToken == token)
        if !accepted {
            _rejectedLateLineCount += 1
        }
        gateLock.unlock()
        guard accepted else { return false }

        queue.async {
            // Re-check inside serial queue in case invalidation raced with dispatch.
            self.gateLock.lock()
            let stillActive = (self.activeToken == token)
            if !stillActive {
                self._rejectedLateLineCount += 1
            }
            self.gateLock.unlock()
            guard stillActive else { return }

            if !self.sawLine {
                self.sawLine = true
                self.onFirstLine?()
            }
            let emitted = self.parser.consume(line + "\n")
            if !emitted.isEmpty {
                self.pending.append(contentsOf: emitted)
            }
        }
        return true
    }

    private func tokenIsActive(_ token: UUID) -> Bool {
        gateLock.lock()
        defer { gateLock.unlock() }
        return activeToken == token
    }

    private func flush(for token: UUID) {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        let onUpdate = self.onUpdate
        Task {
            let changed = await self.store.record(batch)
            if !changed.isEmpty {
                let all = await self.store.all()
                let stillActive = self.tokenIsActive(token)
                if stillActive {
                    onUpdate?(all)
                }
            }
        }
    }

    public func end(token: UUID) async -> [CapturedNotificationSound] {
        invalidate(token: token)
        return await withCheckedContinuation { continuation in
            queue.async {
                self.timer?.cancel()
                self.timer = nil
                let batch = self.pending
                self.pending.removeAll(keepingCapacity: true)
                self.onFirstLine = nil
                self.onUpdate = nil
                Task {
                    if !batch.isEmpty {
                        _ = await self.store.record(batch)
                    }
                    let all = await self.store.all()
                    continuation.resume(returning: all)
                }
            }
        }
    }
}

/// Real notification sound capture engine coordinating `DeviceConsole`,
/// `CaptureSink`, `CapturedSoundStore`, an 8-second connection watchdog,
/// and strict post-stop stale callback rejection.
public actor CaptureSession {
    public private(set) var state: CaptureState = .idle
    public private(set) var capturedSounds: [CapturedNotificationSound] = []
    public private(set) var lastMessage: String?

    public let store: CapturedSoundStore
    public let sink: CaptureSink

    private let console: DeviceConsole
    private let keepAlive: CaptureKeepAlive?
    private let connectTimeout: TimeInterval

    private var captureTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var activeToken: UUID?

    public init(
        console: DeviceConsole = .shared,
        store: CapturedSoundStore,
        keepAlive: CaptureKeepAlive? = nil,
        connectTimeout: TimeInterval = 8.0,
        flushInterval: TimeInterval = 0.5
    ) {
        self.console = console
        self.store = store
        self.sink = CaptureSink(store: store, flushInterval: flushInterval)
        self.keepAlive = keepAlive
        self.connectTimeout = max(0.05, connectTimeout)
    }

    public var isRunning: Bool { state.isRunning }

    public func loadCached() async {
        capturedSounds = await store.all()
    }

    /// Starts syslog notification capture. Refuses cleanly when the native backend
    /// is unavailable — never fabricates capture data.
    public func start(pairingPath: String, loopbackHost: String = "") {
        guard !state.isRunning, captureTask == nil else { return }
        guard console.isAvailable else {
            let text = DeviceConsoleError.unavailable.localizedDescription
            lastMessage = text
            state = .failed(text)
            return
        }

        let token = UUID()
        activeToken = token
        lastMessage = nil
        state = .connecting
        keepAlive?.start()

        let hosts = LoopbackRoute.candidateHosts(userConfigured: loopbackHost.isEmpty ? [] : [loopbackHost])
        console.setTargetHosts(hosts)

        sink.begin(
            token: token,
            onFirstLine: { [weak self] in
                Task { await self?.handleFirstLine(token: token) }
            },
            onUpdate: { [weak self] updated in
                Task { await self?.handleSoundsUpdated(token: token, sounds: updated) }
            }
        )

        let timeoutNanos = UInt64(connectTimeout * 1_000_000_000)
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanos)
            guard !Task.isCancelled, let self else { return }
            await self.abortIfStillConnecting(
                token: token,
                message: "Cannot reach the device console within \(Int(self.connectTimeout))s. Ensure loopback VPN or direct lockdown route is active."
            )
        }

        let sink = self.sink
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.console.runSyslog(pairingPath: pairingPath) { line in
                    _ = sink.ingest(line, token: token)
                }
                await self.finish(token: token, targetState: .stopped)
            } catch is CancellationError {
                await self.finish(token: token, targetState: .stopped)
            } catch DeviceConsoleError.cancelled {
                await self.finish(token: token, targetState: .stopped)
            } catch {
                let message = error.localizedDescription
                let hasCaptured = await self.hasCapturedData()
                if hasCaptured {
                    await self.finish(token: token, targetState: .stopped)
                } else {
                    await self.finish(token: token, targetState: .failed(message))
                }
            }
        }
    }

    /// Stops capture immediately, invalidates the active token so any late callbacks
    /// are rejected, cancels the underlying `DeviceConsole` generation, and flushes
    /// pre-stop buffered captures cleanly.
    public func stop() async {
        watchdogTask?.cancel()
        watchdogTask = nil

        if let token = activeToken {
            sink.invalidate(token: token)
        }
        console.cancelCurrent()

        let task = captureTask
        task?.cancel()
        if let task {
            await task.value
        } else if let token = activeToken {
            await finish(token: token, targetState: .stopped)
        }
    }

    public func waitForCompletion() async {
        if let task = captureTask {
            await task.value
        }
    }

    private func handleFirstLine(token: UUID) {
        guard activeToken == token, state == .connecting else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        state = .capturing
    }

    private func handleSoundsUpdated(token: UUID, sounds: [CapturedNotificationSound]) {
        guard activeToken == token else { return }
        capturedSounds = sounds
    }

    private func hasCapturedData() -> Bool {
        !capturedSounds.isEmpty
    }

    private func abortIfStillConnecting(token: UUID, message: String) async {
        guard activeToken == token, state == .connecting else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        sink.invalidate(token: token)
        console.cancelCurrent()
        captureTask?.cancel()
        lastMessage = message
        state = .failed(message)
        keepAlive?.stop()
    }

    private func finish(token: UUID, targetState: CaptureState) async {
        guard activeToken == token else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        let flushed = await sink.end(token: token)
        capturedSounds = flushed
        activeToken = nil
        captureTask = nil
        keepAlive?.stop()

        if case .failed = state, targetState == .stopped {
            return
        }
        state = targetState
        if case .failed(let message) = targetState {
            lastMessage = message
        }
    }
}
