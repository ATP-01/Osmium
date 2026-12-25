// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (DeviceConsole.swift, DeviceConnectionModel.swift,
// DevicePairingStore.swift, LoopbackRoute.swift, PairableHostAdvertiser.swift).

import Darwin
import Foundation
import Network
#if canImport(GXDeviceConsole)
import GXDeviceConsole
#endif

// MARK: - Loopback Route Discovery & Probing

public enum LoopbackRoute {
    public static let rsdPort: UInt16 = 49152
    public static let lockdownPort: UInt16 = 62078

    /// Well-known loopback-VPN gateways plus user-configured hosts.
    /// Deliberately excludes `127.0.0.1` and `::1` (dialling them wedges remotepairingdeviced).
    public static func candidateHosts(userConfigured: [String]) -> [String] {
        var hosts: [String] = []
        for host in userConfigured {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "127.0.0.1" && trimmed != "::1" && !hosts.contains(trimmed) {
                hosts.append(trimmed)
            }
        }
        for fallback in ["10.7.0.1", "10.7.0.2", "10.7.0.3", "10.0.0.1", "172.16.0.1"] where !hosts.contains(fallback) {
            hosts.append(fallback)
        }
        return hosts
    }

    public static func firstReachable(in hosts: [String], port: UInt16 = rsdPort, timeout: TimeInterval = 1.2) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask {
                    await probeNonLoopback(host: host, port: port, timeout: timeout) ? host : nil
                }
            }
            for await result in group {
                if let host = result {
                    group.cancelAll()
                    return host
                }
            }
            return nil
        }
    }

    public static func directMappedHosts() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { Darwin.freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard let sa = current.pointee.ifa_addr,
                  !name.hasPrefix("lo"),
                  !name.hasPrefix("utun")
            else {
                continue
            }
            let family = sa.pointee.sa_family
            if family == UInt8(AF_INET) {
                var addr = sockaddr_in()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var inAddr = addr.sin_addr
                if Darwin.inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let mapped = "::ffff:" + String(cString: buf)
                    if !out.contains(mapped) { out.append(mapped) }
                }
            } else if family == UInt8(AF_INET6) {
                var addr = sockaddr_in6()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in6>.size)
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var in6 = addr.sin6_addr
                if Darwin.inet_ntop(AF_INET6, &in6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    let v6 = String(cString: buf).lowercased()
                    if !v6.hasPrefix("fe80:"), v6 != "::1", !v6.hasPrefix("::ffff:"), !out.contains(v6) {
                        out.append(v6)
                    }
                }
            }
        }
        return out
    }

    public static func firstDirectReachable(in hosts: [String], port: UInt16 = lockdownPort, timeout: TimeInterval = 1.2) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask {
                    await probeDirectBSD(host: host, port: port, timeout: timeout) ? host : nil
                }
            }
            for await result in group {
                if let host = result {
                    group.cancelAll()
                    return host
                }
            }
            return nil
        }
    }

    private static func probeDirectBSD(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        await Task.detached(priority: .utility) {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            guard Darwin.inet_pton(AF_INET6, host, &sin6.sin6_addr) == 1 else { return false }
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let rc = withUnsafePointer(to: &sin6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if rc == 0 { return true }
            guard errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(timeout * 1000))
            guard pr > 0 else { return false }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            return soErr == 0
        }.value
    }

    private static func probeNonLoopback(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let params = NWParameters.tcp
        params.prohibitedInterfaceTypes = [.loopback]
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        return await withCheckedContinuation { continuation in
            let gate = OneShotGate()
            let finish: @Sendable (Bool) -> Void = { ok in
                if gate.claim() {
                    connection.cancel()
                    continuation.resume(returning: ok)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }
}

private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

// MARK: - Bonjour Pairable Host Advertiser (Adapted from Locus / GestaltX)

public final class PairableHostAdvertiser: PairableHostAdvertising, @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NWListener?
    private var relay: RelayPipe?
    private var targetPort: UInt16 = 0

    public init() {}

    public func publish(port: UInt16, serviceID: String, txt: [String: String]) {
        stop()

        var record = NWTXTRecord()
        for (key, value) in txt {
            record[key] = value
        }

        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.includePeerToPeer = true

            let newListener = try NWListener(using: parameters)
            newListener.service = NWListener.Service(
                name: serviceID,
                type: "_remotepairing-pairable-host._tcp",
                domain: "local",
                txtRecord: record
            )
            newListener.newConnectionHandler = { [weak self] connection in
                self?.relayInbound(connection)
            }

            lock.lock()
            targetPort = port
            listener = newListener
            lock.unlock()

            newListener.start(queue: .global(qos: .userInitiated))
        } catch {
            stop()
        }
    }

    public func stop() {
        lock.lock()
        let activeRelay = relay
        let activeListener = listener
        relay = nil
        listener = nil
        targetPort = 0
        lock.unlock()

        activeRelay?.cancel()
        activeListener?.cancel()
    }

    private func relayInbound(_ inbound: NWConnection) {
        lock.lock()
        let oldRelay = relay
        let portValue = targetPort
        lock.unlock()

        oldRelay?.cancel()
        guard portValue > 0, let port = NWEndpoint.Port(rawValue: portValue) else {
            inbound.cancel()
            return
        }
        let outbound = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let pipe = RelayPipe(inbound: inbound, outbound: outbound)
        lock.lock()
        relay = pipe
        lock.unlock()
        pipe.start()
    }
}

private final class RelayPipe: @unchecked Sendable {
    private let inbound: NWConnection
    private let outbound: NWConnection
    private let queue = DispatchQueue(label: "me.atp12138.osmium.pairable.relay")

    init(inbound: NWConnection, outbound: NWConnection) {
        self.inbound = inbound
        self.outbound = outbound
    }

    func start() {
        inbound.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.cancel() }
            if case .cancelled = state { self?.cancel() }
        }
        outbound.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.pump(from: self.inbound, to: self.outbound)
                self.pump(from: self.outbound, to: self.inbound)
            case .failed, .cancelled:
                self.cancel()
            default:
                break
            }
        }
        inbound.start(queue: queue)
        outbound.start(queue: queue)
    }

    func cancel() {
        inbound.cancel()
        outbound.cancel()
    }

    private func pump(from: NWConnection, to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if error != nil {
                self.cancel()
                return
            }
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil || complete {
                        self.cancel()
                    } else {
                        self.pump(from: from, to: to)
                    }
                })
            } else if complete {
                self.cancel()
            } else {
                self.pump(from: from, to: to)
            }
        }
    }
}

// MARK: - Device Pairing Store

public actor DevicePairingStore {
    private struct Cache: Codable {
        let version: Int
        let device: String
        var record: DevicePairingRecord?
    }

    private static let schemaVersion = 1

    private let directory: URL
    private let device: String
    private var record: DevicePairingRecord?
    private var loaded = false

    public init(directory: URL, device: String) {
        self.directory = directory
        self.device = device
    }

    private var indexURL: URL { directory.appendingPathComponent("Pairing.plist") }

    public var expectedNativePath: String {
        directory.appendingPathComponent("Native/osmium_pairing.plist").path
    }

    public nonisolated var importedClassicPath: String {
        directory.appendingPathComponent("Native/lockdown_pairing.plist").path
    }

    public nonisolated func hasImportedClassic() -> Bool {
        FileManager.default.fileExists(atPath: importedClassicPath)
    }

    /// Imports a classic Mac lockdown pairing plist after validating required keys
    /// (`HostID`, `HostCertificate`, `RootCertificate`). Takes precedence over RPPairing.
    public nonisolated func importClassic(from url: URL) throws {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = plist as? [String: Any],
              let hostID = dict["HostID"] as? String, !hostID.isEmpty,
              dict["HostCertificate"] != nil,
              dict["RootCertificate"] != nil
        else {
            throw DeviceConsoleError.pairingFileInvalid(
                "Not a valid classic lockdown pairing file (missing HostID/HostCertificate/RootCertificate)."
            )
        }
        let nativeDir = directory.appendingPathComponent("Native", isDirectory: true)
        try FileManager.default.createDirectory(at: nativeDir, withIntermediateDirectories: true)
        // Stage beside the live file, verify the staged copy by reread,
        // then rename over the live file. Any failure restores the
        // previous classic file instead of leaving a half-verified one
        // installed.
        let liveURL = URL(fileURLWithPath: importedClassicPath)
        let previousData = try? Data(contentsOf: liveURL)
        let stagedURL = nativeDir.appendingPathComponent(
            "lockdown_pairing.tmp-\(UUID().uuidString).plist"
        )
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        do {
            try data.write(to: stagedURL, options: [.completeFileProtection])
            try Self.validateClassicPairingFile(at: stagedURL)
            if FileManager.default.fileExists(atPath: liveURL.path) {
                _ = try FileManager.default.replaceItemAt(liveURL, withItemAt: stagedURL)
            } else {
                try FileManager.default.moveItem(at: stagedURL, to: liveURL)
            }
            try Self.validateClassicPairingFile(at: liveURL)
        } catch {
            if let previousData {
                try? previousData.write(
                    to: liveURL, options: [.atomic, .completeFileProtection]
                )
            } else {
                try? FileManager.default.removeItem(at: liveURL)
            }
            throw error
        }
    }

    private nonisolated static func validateClassicPairingFile(at url: URL) throws {
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = plist as? [String: Any],
              let hostID = dict["HostID"] as? String, !hostID.isEmpty,
              dict["HostCertificate"] != nil,
              dict["RootCertificate"] != nil
        else {
            throw DeviceConsoleError.pairingFileInvalid(
                "The classic pairing file failed reread validation."
            )
        }
    }

    public nonisolated func removeImportedClassic() throws {
        if FileManager.default.fileExists(atPath: importedClassicPath) {
            try FileManager.default.removeItem(atPath: importedClassicPath)
        }
    }

    public func pairingDirectory() -> URL {
        let dir = directory.appendingPathComponent("Native", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = dir
        try? mutable.setResourceValues(values)
        return dir
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard !device.isEmpty,
              let values = try? indexURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= 256 * 1024,
              let data = try? Data(contentsOf: indexURL),
              let cache = try? PropertyListDecoder().decode(Cache.self, from: data),
              cache.version == Self.schemaVersion,
              cache.device == device
        else {
            return
        }
        record = cache.record
        if var current = record, !FileManager.default.fileExists(atPath: current.pairingFilePath) {
            if FileManager.default.fileExists(atPath: expectedNativePath) {
                current.pairingFilePath = expectedNativePath
                record = current
                try? save()
            }
        }
    }

    private func save() throws {
        guard !device.isEmpty else { return }
        let data = try PropertyListEncoder().encode(Cache(version: Self.schemaVersion, device: device, record: record))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: indexURL, options: [.atomic, .completeFileProtection])
    }

    public func current() -> DevicePairingRecord? {
        loadIfNeeded()
        return record
    }

    public func currentPairingPath() -> String? {
        if FileManager.default.fileExists(atPath: importedClassicPath) {
            return importedClassicPath
        }
        loadIfNeeded()
        guard var current = record else { return nil }
        if FileManager.default.fileExists(atPath: current.pairingFilePath) {
            return current.pairingFilePath
        }
        guard FileManager.default.fileExists(atPath: expectedNativePath) else { return nil }
        current.pairingFilePath = expectedNativePath
        record = current
        try? save()
        return expectedNativePath
    }

    /// Persists a pairing record. Persistence failure throws instead of
    /// being swallowed: the caller must not report a durable pairing
    /// that a relaunch would lose. The in-memory record is kept so the
    /// current session can still use the pairing file.
    public func store(_ new: DevicePairingRecord) throws {
        loadIfNeeded()
        record = new
        try save()
    }

    public func markConnected(at date: Date = Date()) {
        loadIfNeeded()
        guard var current = record else { return }
        current.lastConnected = date
        record = current
        // A last-connected timestamp is best-effort metadata, unlike the
        // pairing record itself.
        try? save()
    }

    public func savedHostAltIRKHex() -> String {
        loadIfNeeded()
        return record?.hostAltIRKHex ?? ""
    }

    /// Forgets the pairing record and deletes local native pairing files.
    public func clear(includeImportedClassic: Bool = true) {
        loadIfNeeded()
        if let path = record?.pairingFilePath, !path.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? FileManager.default.removeItem(atPath: expectedNativePath)
        if includeImportedClassic {
            try? removeImportedClassic()
        }
        record = nil
        try? FileManager.default.removeItem(at: indexURL)
    }
}

// MARK: - Native C ABI Backend (GXDeviceConsole.h / gx_device_console)

public final class NativeDeviceConsoleBackend: DeviceConsoleBackend, @unchecked Sendable {
    public init() {}

    public var isAvailable: Bool {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        return true
        #else
        return false
        #endif
    }

    public func setTargetHosts(_ hosts: [String]) {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        let cstrings = hosts.map { strdup($0) }
        defer { cstrings.forEach { free($0) } }
        var pointers = cstrings.map { UnsafePointer<CChar>($0) }
        pointers.withUnsafeMutableBufferPointer { buf in
            gx_console_set_target_hosts(buf.baseAddress, buf.count)
        }
        #else
        _ = hosts
        #endif
    }

    public func clearTargetHosts() {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        gx_console_clear_target_hosts()
        #endif
    }

    public func beginSession() -> UInt64 {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        return gx_session_begin()
        #else
        return 0
        #endif
    }

    public func cancelSession(generation: UInt64) {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        if generation != 0 {
            gx_session_cancel(generation)
        }
        #else
        _ = generation
        #endif
    }

    public func runPairing(
        generation: UInt64,
        bindAddr: String,
        port: UInt16,
        name: String,
        model: String,
        outPath: String,
        altIRKHex: String,
        ready: @escaping @Sendable (_ serviceID: String, _ port: UInt16, _ txt: [String: String]) -> Void,
        pin: @escaping @Sendable (_ pin: String) -> Void
    ) async throws -> DevicePairingOutcome {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let box = NativePairCallbackBox(ready: ready, pin: pin)
                let ctx = Unmanaged.passRetained(box).toOpaque()
                defer { Unmanaged<NativePairCallbackBox>.fromOpaque(ctx).release() }

                var out = GXPairResult()
                let code = bindAddr.withCString { ba in
                    name.withCString { nm in
                        model.withCString { md in
                            outPath.withCString { op in
                                altIRKHex.withCString { irk in
                                    gx_pairing_run_host(generation, ba, port, nm, md, op, irk, nativePairReadyThunk, nativePairPinThunk, ctx, &out)
                                }
                            }
                        }
                    }
                }
                defer { gx_pair_result_free(&out) }

                if code == 0 {
                    continuation.resume(returning: DevicePairingOutcome(
                        deviceName: Self.cString(out.device_name),
                        deviceModel: Self.cString(out.device_model),
                        deviceUDID: Self.cString(out.device_udid),
                        pairingFilePath: Self.cString(out.pairing_file_path),
                        hostAltIRKHex: Self.cString(out.host_alt_irk_hex)
                    ))
                } else if code == 3 {
                    continuation.resume(throwing: DeviceConsoleError.invalidGeneration)
                } else {
                    continuation.resume(throwing: DeviceConsoleError.failed(Self.cString(out.error, fallback: "Pairing failed.")))
                }
            }
        }
        #else
        _ = (generation, bindAddr, port, name, model, outPath, altIRKHex, ready, pin)
        throw DeviceConsoleError.unavailable
        #endif
    }

    public func runSyslog(
        generation: UInt64,
        pairingPath: String,
        line: @escaping @Sendable (_ line: String) -> Void
    ) async throws {
        #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let box = NativeLineCallbackBox(line: line)
                let ctx = Unmanaged.passRetained(box).toOpaque()
                defer { Unmanaged<NativeLineCallbackBox>.fromOpaque(ctx).release() }

                var errorPtr: UnsafeMutablePointer<CChar>?
                let code = pairingPath.withCString { pp in
                    gx_syslog_run(generation, pp, nativeSyslogLineThunk, ctx, &errorPtr)
                }
                if code == 0 {
                    continuation.resume()
                } else if code == 3 {
                    if let errorPtr { gx_string_free(errorPtr) }
                    continuation.resume(throwing: DeviceConsoleError.invalidGeneration)
                } else {
                    let message = errorPtr.map { String(cString: $0) } ?? "Syslog capture stopped."
                    if let errorPtr { gx_string_free(errorPtr) }
                    continuation.resume(throwing: DeviceConsoleError.failed(message))
                }
            }
        }
        #else
        _ = (generation, pairingPath, line)
        throw DeviceConsoleError.unavailable
        #endif
    }

    #if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
    private static func cString(_ ptr: UnsafeMutablePointer<CChar>?, fallback: String = "") -> String {
        guard let ptr else { return fallback }
        return String(cString: ptr)
    }
    #endif
}

#if GXDEVICECONSOLE || OSMIUM_DEVICE_CONSOLE
private final class NativePairCallbackBox {
    let ready: @Sendable (String, UInt16, [String: String]) -> Void
    let pin: @Sendable (String) -> Void
    init(
        ready: @escaping @Sendable (String, UInt16, [String: String]) -> Void,
        pin: @escaping @Sendable (String) -> Void
    ) {
        self.ready = ready
        self.pin = pin
    }
}

private final class NativeLineCallbackBox {
    let line: @Sendable (String) -> Void
    init(line: @escaping @Sendable (String) -> Void) {
        self.line = line
    }
}

private let nativePairReadyThunk: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?,
    UInt16,
    UnsafePointer<UnsafePointer<CChar>?>?,
    UnsafePointer<UnsafePointer<CChar>?>?,
    Int
) -> Void = { ctx, serviceID, port, keys, vals, count in
    guard let ctx else { return }
    let box = Unmanaged<NativePairCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    let id = serviceID.map { String(cString: $0) } ?? ""
    var txt: [String: String] = [:]
    if let keys, let vals {
        for i in 0..<count {
            if let k = keys[i], let v = vals[i] {
                txt[String(cString: k)] = String(cString: v)
            }
        }
    }
    box.ready(id, port, txt)
}

private let nativePairPinThunk: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { ctx, pin in
    guard let ctx, let pin else { return }
    let box = Unmanaged<NativePairCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.pin(String(cString: pin))
}

private let nativeSyslogLineThunk: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { ctx, line in
    guard let ctx, let line else { return }
    let box = Unmanaged<NativeLineCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.line(String(cString: line))
}
#endif

// MARK: - Generation-Guarded DeviceConsole Wrapper

/// Swift lifecycle wrapper around `DeviceConsoleBackend`.
///
/// Guarantees:
/// - Serialized execution (one active pairing OR syslog capture at a time)
/// - Strict generation tracking: stopping or cancelling immediately invalidates
///   the active generation so late/stale callbacks are dropped without reaching callers.
public final class DeviceConsole: @unchecked Sendable {
    public static let shared = DeviceConsole()

    private let backend: DeviceConsoleBackend
    private let lock = NSLock()
    private var activeGeneration: UInt64 = 0
    private var _rejectedStaleCallbackCount: Int = 0

    public init(backend: DeviceConsoleBackend = NativeDeviceConsoleBackend()) {
        self.backend = backend
    }

    public var isAvailable: Bool {
        backend.isAvailable
    }

    public var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return activeGeneration
    }

    public var rejectedStaleCallbackCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _rejectedStaleCallbackCount
    }

    public func isGenerationActive(_ generation: UInt64) -> Bool {
        guard generation != 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        return activeGeneration == generation
    }

    public func setTargetHosts(_ hosts: [String]) {
        backend.setTargetHosts(hosts)
    }

    public func clearTargetHosts() {
        backend.clearTargetHosts()
    }

    /// Cancels the active session immediately and invalidates its generation so all
    /// subsequent callbacks for that generation are rejected.
    @discardableResult
    public func cancelCurrent() -> UInt64 {
        lock.lock()
        let g = activeGeneration
        activeGeneration = 0
        lock.unlock()
        if g != 0 {
            backend.cancelSession(generation: g)
        }
        return g
    }

    public func cancel(generation: UInt64) {
        guard generation != 0 else { return }
        lock.lock()
        let shouldCancel = (activeGeneration == generation)
        if shouldCancel {
            activeGeneration = 0
        }
        lock.unlock()
        if shouldCancel {
            backend.cancelSession(generation: generation)
        }
    }

    public func runPairing(
        bindAddr: String = "0.0.0.0",
        port: UInt16 = 0,
        name: String = "Osmium",
        model: String = "iPhone",
        outPath: String,
        altIRKHex: String = "",
        ready: @escaping @Sendable (_ serviceID: String, _ port: UInt16, _ txt: [String: String]) -> Void,
        pin: @escaping @Sendable (_ pin: String) -> Void
    ) async throws -> DevicePairingOutcome {
        guard backend.isAvailable else { throw DeviceConsoleError.unavailable }

        let generation = try reserveGeneration()
        defer { releaseGeneration(generation) }

        let guardedReady: @Sendable (String, UInt16, [String: String]) -> Void = { [weak self] serviceID, boundPort, txt in
            guard let self, self.acceptCallback(for: generation) else { return }
            ready(serviceID, boundPort, txt)
        }
        let guardedPin: @Sendable (String) -> Void = { [weak self] pinCode in
            guard let self, self.acceptCallback(for: generation) else { return }
            pin(pinCode)
        }

        let outcome = try await backend.runPairing(
            generation: generation,
            bindAddr: bindAddr,
            port: port,
            name: name,
            model: model,
            outPath: outPath,
            altIRKHex: altIRKHex,
            ready: guardedReady,
            pin: guardedPin
        )
        guard isGenerationActive(generation) else {
            throw DeviceConsoleError.cancelled
        }
        return outcome
    }

    public func runSyslog(
        pairingPath: String,
        line: @escaping @Sendable (_ line: String) -> Void
    ) async throws {
        guard backend.isAvailable else { throw DeviceConsoleError.unavailable }

        let generation = try reserveGeneration()
        defer { releaseGeneration(generation) }

        let guardedLine: @Sendable (String) -> Void = { [weak self] text in
            guard let self, self.acceptCallback(for: generation) else { return }
            line(text)
        }

        try await backend.runSyslog(generation: generation, pairingPath: pairingPath, line: guardedLine)
    }

    private func reserveGeneration() throws -> UInt64 {
        lock.lock()
        guard activeGeneration == 0 else {
            lock.unlock()
            throw DeviceConsoleError.busy
        }
        let g = backend.beginSession()
        guard g != 0 else {
            lock.unlock()
            throw DeviceConsoleError.busy
        }
        activeGeneration = g
        lock.unlock()
        return g
    }

    private func releaseGeneration(_ generation: UInt64) {
        lock.lock()
        if activeGeneration == generation {
            activeGeneration = 0
        }
        lock.unlock()
    }

    private func acceptCallback(for generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if activeGeneration == generation && generation != 0 {
            return true
        }
        _rejectedStaleCallbackCount += 1
        return false
    }
}

// MARK: - Device Pairing Session (Self-Pairing, Cancel, Forget, Classic Import)

public actor DevicePairingSession {
    public private(set) var state: DevicePairingState = .idle
    public private(set) var activePin: String?
    public private(set) var record: DevicePairingRecord?
    public private(set) var vpnState: LoopbackVPNState = .unknown
    public private(set) var lastMessage: String?

    public var backendAvailable: Bool { console.isAvailable }
    public var hasClassicPairing: Bool { store.hasImportedClassic() }

    private let console: DeviceConsole
    private let store: DevicePairingStore
    private let advertiser: PairableHostAdvertising
    private let keepAlive: CaptureKeepAlive?
    private let hostName: String
    private let hostModel: String

    private var pairingTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var pendingTempPairingPath: String?

    public init(
        console: DeviceConsole = .shared,
        store: DevicePairingStore,
        advertiser: PairableHostAdvertising = PairableHostAdvertiser(),
        keepAlive: CaptureKeepAlive? = nil,
        hostName: String = "Osmium",
        hostModel: String = "iPhone"
    ) {
        self.console = console
        self.store = store
        self.advertiser = advertiser
        self.keepAlive = keepAlive
        self.hostName = hostName
        self.hostModel = hostModel
    }

    public func load() async {
        let existing = await store.current()
        if let existing, await store.currentPairingPath() != nil {
            self.record = existing
            self.state = .paired(existing)
            self.lastMessage = nil
        } else if store.hasImportedClassic() {
            self.record = nil
            self.state = .paired(nil)
            self.lastMessage = nil
        } else if existing != nil {
            self.record = existing
            self.state = .idle
            self.lastMessage = "Saved pairing file is missing; pair again before capturing."
        } else {
            self.record = nil
            self.state = .idle
            self.lastMessage = nil
        }
    }

    public func beginPairing(bindAddr: String = "0.0.0.0", port: UInt16 = 0) async {
        guard pairingTask == nil else { return }
        guard console.isAvailable else {
            let text = DeviceConsoleError.unavailable.localizedDescription
            lastMessage = text
            state = .failed(text)
            return
        }

        let token = UUID()
        activeToken = token
        activePin = nil
        lastMessage = nil
        state = .advertising(serviceID: nil, port: nil)
        keepAlive?.start()

        // Always pair into a temp file beside the live one: a failed or
        // cancelled re-pair must never destroy the working pairing.
        // The temp file is validated and renamed over the live file
        // only on success.
        let outPath = await store.pairingDirectory()
            .appendingPathComponent("osmium_pairing.tmp-\(UUID().uuidString).plist").path
        pendingTempPairingPath = outPath
        let altIRK = await store.savedHostAltIRKHex()
        let priorRecord = record

        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.console.runPairing(
                    bindAddr: bindAddr,
                    port: port,
                    name: self.hostName,
                    model: self.hostModel,
                    outPath: outPath,
                    altIRKHex: altIRK,
                    ready: { serviceID, boundPort, txt in
                        Task {
                            await self.handleReady(token: token, serviceID: serviceID, port: boundPort, txt: txt)
                        }
                    },
                    pin: { pinCode in
                        Task {
                            await self.handlePin(token: token, pin: pinCode)
                        }
                    }
                )
                await self.finishPairingSuccess(token: token, outcome: outcome)
            } catch is CancellationError {
                await self.finishPairingCancelled(token: token, priorRecord: priorRecord)
            } catch DeviceConsoleError.cancelled {
                await self.finishPairingCancelled(token: token, priorRecord: priorRecord)
            } catch {
                await self.finishPairingFailure(token: token, message: error.localizedDescription)
            }
        }
    }

    /// Cancels an in-flight pairing immediately, stops Bonjour advertisement,
    /// invalidates the session token so late callbacks are dropped, and cleans up
    /// any incomplete pairing artifact.
    public func cancelPairing() async {
        let wasActive = (activeToken != nil || pairingTask != nil)
        activeToken = nil
        console.cancelCurrent()
        advertiser.stop()
        keepAlive?.stop()

        let task = pairingTask
        pairingTask = nil
        task?.cancel()
        if let task {
            await task.value
        }

        if let tempPath = pendingTempPairingPath {
            try? FileManager.default.removeItem(atPath: tempPath)
            pendingTempPairingPath = nil
        }

        activePin = nil
        if wasActive {
            if let record {
                state = .paired(record)
            } else if store.hasImportedClassic() {
                state = .paired(nil)
            } else {
                state = .idle
            }
        }
    }

    /// Removes all saved local pairing records/files. Refused while a
    /// pairing is advertising/in flight; cancel it first.
    public func forgetPairing(includeImportedClassic: Bool = true) async {
        guard pairingTask == nil else { return }
        await store.clear(includeImportedClassic: includeImportedClassic)
        record = nil
        activePin = nil
        lastMessage = nil
        state = store.hasImportedClassic() ? .paired(nil) : .idle
    }

    public func importClassicPairing(from url: URL) throws {
        guard pairingTask == nil else {
            throw DeviceConsoleError.failed(
                "Cancel the active pairing before importing a classic pairing file."
            )
        }
        try store.importClassic(from: url)
        activePin = nil
        lastMessage = nil
        state = .paired(record)
    }

    public func removeClassicPairing() async {
        guard pairingTask == nil else { return }
        try? store.removeImportedClassic()
        await load()
    }

    public func currentPairingPath() async -> String? {
        await store.currentPairingPath()
    }

    public func waitForPairingCompletion() async {
        if let task = pairingTask {
            await task.value
        }
    }

    private static func validatePairingFile(atPath path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard !data.isEmpty else {
            throw DeviceConsoleError.pairingFileInvalid("The pairing file is empty.")
        }
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = plist as? [String: Any], !dict.isEmpty else {
            throw DeviceConsoleError.pairingFileInvalid(
                "The pairing file is not a non-empty property list."
            )
        }
    }

    private func handleReady(token: UUID, serviceID: String, port: UInt16, txt: [String: String]) {
        guard activeToken == token else { return }
        advertiser.publish(port: port, serviceID: serviceID, txt: txt)
        state = .advertising(serviceID: serviceID, port: port)
    }

    private func handlePin(token: UUID, pin: String) {
        guard activeToken == token else { return }
        activePin = pin
        state = .pairing(pin: pin)
    }

    private func finishPairingSuccess(token: UUID, outcome: DevicePairingOutcome) async {
        defer {
            advertiser.stop()
            keepAlive?.stop()
            if activeToken == token {
                activeToken = nil
                pairingTask = nil
            }
        }
        guard activeToken == token else { return }
        // Success requires the produced file to exist, parse, and
        // survive an atomic rename over the live pairing file plus a
        // readback. Anything less keeps the previous pairing and
        // reports failure instead of a hollow paired state.
        let livePath = await store.expectedNativePath
        do {
            try Self.validatePairingFile(atPath: outcome.pairingFilePath)
            let liveURL = URL(fileURLWithPath: livePath)
            let tempURL = URL(fileURLWithPath: outcome.pairingFilePath)
            if tempURL.path != liveURL.path {
                if FileManager.default.fileExists(atPath: liveURL.path) {
                    _ = try FileManager.default.replaceItemAt(liveURL, withItemAt: tempURL)
                } else {
                    try FileManager.default.moveItem(at: tempURL, to: liveURL)
                }
            }
            try Self.validatePairingFile(atPath: livePath)
        } catch {
            if let tempPath = pendingTempPairingPath {
                try? FileManager.default.removeItem(atPath: tempPath)
                pendingTempPairingPath = nil
            }
            activePin = nil
            let message = "Pairing file validation failed: \(error.localizedDescription)"
            lastMessage = message
            state = .failed(message)
            return
        }
        let newRecord = DevicePairingRecord(
            deviceName: outcome.deviceName,
            deviceModel: outcome.deviceModel,
            deviceUDID: outcome.deviceUDID,
            pairingFilePath: livePath,
            hostAltIRKHex: outcome.hostAltIRKHex,
            pairedAt: Date(),
            lastConnected: nil
        )
        pendingTempPairingPath = nil
        record = newRecord
        activePin = nil
        do {
            try await store.store(newRecord)
            state = .paired(newRecord)
        } catch {
            let message = "Paired, but the pairing record could not be saved: \(error.localizedDescription)"
            lastMessage = message
            state = .failed(message)
        }
    }

    private func finishPairingCancelled(token: UUID, priorRecord: DevicePairingRecord?) {
        advertiser.stop()
        keepAlive?.stop()
        if let tempPath = pendingTempPairingPath {
            try? FileManager.default.removeItem(atPath: tempPath)
            pendingTempPairingPath = nil
        }
        guard activeToken == token else { return }
        activeToken = nil
        pairingTask = nil
        activePin = nil
        if let priorRecord {
            state = .paired(priorRecord)
        } else if store.hasImportedClassic() {
            state = .paired(nil)
        } else {
            state = .idle
        }
    }

    private func finishPairingFailure(token: UUID, message: String) {
        advertiser.stop()
        keepAlive?.stop()
        if let tempPath = pendingTempPairingPath {
            try? FileManager.default.removeItem(atPath: tempPath)
            pendingTempPairingPath = nil
        }
        guard activeToken == token else { return }
        activeToken = nil
        pairingTask = nil
        activePin = nil
        lastMessage = message
        state = .failed(message)
    }
}
