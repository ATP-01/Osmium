// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WQ Files (WQWebServer.m / WQWebSupport.h) for Osmium.

import Darwin
import Foundation
import Network
import Security
import UniformTypeIdentifiers

// MARK: - Password persistence (Keychain with sandbox UserDefaults fallback)

public final class LANSharePasswordStore: @unchecked Sendable {
    private let service: String
    private let account: String
    private let fallbackDefaultsKey: String
    private let defaults: UserDefaults

    public init(
        service: String = "me.atp12138.osmium.LANShare",
        account: String = "osmium",
        fallbackDefaultsKey: String = "Osmium.LANShare.FixedPassword",
        defaults: UserDefaults = .standard
    ) {
        self.service = service
        self.account = account
        self.fallbackDefaultsKey = fallbackDefaultsKey
        self.defaults = defaults
    }

    public func fixedPassword() -> String? {
        if let stored = defaults.string(forKey: fallbackDefaultsKey), !stored.isEmpty {
            return stored
        }
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8),
              !password.isEmpty
        else {
            return nil
        }
        return password
    }

    public func setFixedPassword(_ password: String?) throws {
        SecItemDelete(baseQuery() as CFDictionary)
        defaults.removeObject(forKey: fallbackDefaultsKey)
        guard let password, !password.isEmpty else { return }
        try LANShareSupport.validateFixedPassword(password)
        var item = baseQuery()
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            defaults.set(password, forKey: fallbackDefaultsKey)
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

// MARK: - Global upload space reservation

private final class LANShareSpaceReservationPool: @unchecked Sendable {
    static let shared = LANShareSpaceReservationPool()
    private let lock = NSLock()
    private var reservedBytes: UInt64 = 0

    func unreservedAvailable(from totalAvailable: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return totalAvailable > reservedBytes ? totalAvailable - reservedBytes : 0
    }

    func reserve(length: UInt64, reservation: UInt64, available: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let unreserved = available > reservedBytes ? available - reservedBytes : 0
        guard LANShareSupport.uploadFits(length: length, available: unreserved),
              reservedBytes <= UInt64.max - reservation
        else {
            return false
        }
        reservedBytes += reservation
        return true
    }

    func release(_ bytes: UInt64) {
        guard bytes > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        reservedBytes -= min(bytes, reservedBytes)
    }
}

private final class LANShareSpaceLease {
    private let bytes: UInt64
    init(bytes: UInt64) { self.bytes = bytes }
    deinit { LANShareSpaceReservationPool.shared.release(bytes) }
}

// MARK: - LAN Share HTTP Server Session

/// Real POSIX/BSD TCP HTTP LAN-sharing engine for a single pinned folder.
///
/// Enforces:
/// - HTTP Basic auth (constant-time comparison) with per-peer & global exponential lockout
/// - Shared root boundary pinning via descriptor-relative `openat(..., O_NOFOLLOW)` + `realpath`
/// - Strict HTTP `Range` parsing (`200`, `206`, `416`)
/// - Upload toggle OFF by default (`allowUploads = false`, `replaceExisting = false`)
/// - Custom header requirement (`X-Osmium-Upload: 1` or `X-WQ-Upload: 1`) against CSRF/CORS
/// - Immediate session revocation, socket shutdown, and staged upload cleanup on stop or network loss
public final class LANShareSession: @unchecked Sendable {
    public struct InterfaceAddress: Sendable, Equatable {
        public let name: String
        public let ipv4: String
    }

    private static let maxHeaderBytes = 16_384
    private static let maxConnections = 12
    private static let maxConnectionsPerPeer = 8
    private static let headerTimeoutSeconds: TimeInterval = 20
    private static let ioChunkSize = 256 * 1024

    public let config: LANShareConfig
    public let username: String
    public let password: String

    private let expectedAuthData: Data
    private let rootCanonicalPath: String
    private let rootEntriesByName: [String: LANShareRootEntry]
    private let sharedCanonicalRoots: [String]
    private let clock: @Sendable () -> Date
    private let wrongPasswordDelay: TimeInterval
    private let onBeforeReplace: (@Sendable (URL) throws -> Void)?

    private let stateLock = NSLock()
    private let publishLock = NSLock()
    private let connectionSlots = DispatchSemaphore(value: LANShareSession.maxConnections)
    private let acceptQueue = DispatchQueue(label: "me.atp12138.osmium.lanshare.accept")
    private let monitorQueue = DispatchQueue(label: "me.atp12138.osmium.lanshare.netmon")

    private var _state: LANShareState = .idle
    private var _stopped = true
    private var _allowUploads: Bool
    private var _replaceExisting: Bool
    private var _listenFD: Int32 = -1
    private var _acceptSource: DispatchSourceRead?
    private var _pathMonitor: NWPathMonitor?
    private var _boundAddress: URL?
    private var _boundInterface: String?
    private var _boundPort: UInt16 = 0

    private var _activeClients: Set<Int32> = []
    private var _peerConnectionCounts: [String: Int] = [:]
    private var _activeUploads: Int = 0
    private var _bytesSent: UInt64 = 0
    private var _bytesReceived: UInt64 = 0
    private var _inFlightStagePaths: Set<String> = []

    private var _peerFailures: [String: Int] = [:]
    private var _peerBlockedUntil: [String: Date] = [:]
    private var _globalAuthFailures: Int = 0
    private var _globalBlockedUntil: Date = .distantPast

    private var _requestHandler: (@Sendable (LANShareRequestLogEntry) -> Void)?
    private var _stateHandler: (@Sendable (LANShareState) -> Void)?

    public init(
        config: LANShareConfig,
        passwordStore: LANSharePasswordStore? = nil,
        wrongPasswordDelay: TimeInterval = 0.8,
        clock: @escaping @Sendable () -> Date = Date.init,
        onBeforeReplace: (@Sendable (URL) throws -> Void)? = nil
    ) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: config.rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LANShareError.invalidRoot(config.rootURL.path)
        }
        let resolvedPassword: String
        if let fixed = config.fixedPassword {
            try LANShareSupport.validateFixedPassword(fixed)
            resolvedPassword = fixed
        } else if let stored = passwordStore?.fixedPassword() {
            try LANShareSupport.validateFixedPassword(stored)
            resolvedPassword = stored
        } else {
            resolvedPassword = LANShareSupport.generateRandomPassword()
        }

        self.config = config
        self.username = config.username.isEmpty ? "osmium" : config.username
        self.password = resolvedPassword
        self.expectedAuthData = Data("\(self.username):\(resolvedPassword)".utf8)
        self._allowUploads = config.allowUploads
        self._replaceExisting = config.replaceExisting
        self.clock = clock
        self.wrongPasswordDelay = max(0, wrongPasswordDelay)
        self.onBeforeReplace = onBeforeReplace

        let rootReal = Self.canonicalRealPath(config.rootURL.path)
        self.rootCanonicalPath = rootReal
        var entryMap: [String: LANShareRootEntry] = [:]
        var roots = [rootReal]
        for entry in config.rootEntries where !entry.name.isEmpty {
            entryMap[entry.name] = entry
            roots.append(Self.canonicalRealPath(entry.path))
        }
        self.rootEntriesByName = entryMap
        self.sharedCanonicalRoots = roots
    }

    deinit {
        stop(reason: .deallocated)
    }

    // MARK: - Observable State & Mutable Toggles

    public var state: LANShareState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    public var address: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _boundAddress
    }

    public var boundPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _boundPort
    }

    public var allowUploads: Bool {
        get {
            publishLock.lock()
            defer { publishLock.unlock() }
            return _allowUploads
        }
        set {
            publishLock.lock()
            _allowUploads = newValue
            publishLock.unlock()
        }
    }

    public var replaceExisting: Bool {
        get {
            publishLock.lock()
            defer { publishLock.unlock() }
            return _replaceExisting
        }
        set {
            publishLock.lock()
            _replaceExisting = newValue
            publishLock.unlock()
        }
    }

    public var activitySnapshot: LANShareActivitySnapshot {
        publishLock.lock()
        let activeConns = _activeClients.count
        let uploads = _activeUploads
        let sent = _bytesSent
        let received = _bytesReceived
        let uploadsOn = _allowUploads
        let replaceOn = _replaceExisting
        publishLock.unlock()
        return LANShareActivitySnapshot(
            activeConnections: activeConns,
            activeUploads: uploads,
            bytesSent: sent,
            bytesReceived: received,
            allowUploads: uploadsOn,
            replaceExisting: replaceOn
        )
    }

    public func setRequestHandler(_ handler: (@Sendable (LANShareRequestLogEntry) -> Void)?) {
        stateLock.lock()
        _requestHandler = handler
        stateLock.unlock()
    }

    public func setStateHandler(_ handler: (@Sendable (LANShareState) -> Void)?) {
        stateLock.lock()
        _stateHandler = handler
        stateLock.unlock()
    }

    // MARK: - Network Interface Discovery

    /// Returns the preferred local IPv4 address: Wi-Fi (`en0`), then wired (`en*`),
    /// then Personal Hotspot (`bridge*`). Ignores loopback and `169.254.*` link-local.
    public static func discoverLocalInterface() -> InterfaceAddress? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&list) == 0, let head = list else { return nil }
        defer { Darwin.freeifaddrs(head) }

        var wifi: InterfaceAddress?
        var wired: InterfaceAddress?
        var hotspot: InterfaceAddress?

        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0
            else {
                continue
            }
            var sin = sockaddr_in()
            memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addr = sin.sin_addr
            guard Darwin.inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ip = String(cString: buffer)
            if ip.hasPrefix("169.254.") { continue }
            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                wifi = InterfaceAddress(name: name, ipv4: ip)
            } else if name.hasPrefix("en"), wired == nil {
                wired = InterfaceAddress(name: name, ipv4: ip)
            } else if name.hasPrefix("bridge"), hotspot == nil {
                hotspot = InterfaceAddress(name: name, ipv4: ip)
            }
        }
        return wifi ?? wired ?? hotspot
    }

    // MARK: - Lifecycle

    @discardableResult
    public func start(enableNetworkMonitor: Bool = true) throws -> URL {
        stateLock.lock()
        if case .running = _state {
            stateLock.unlock()
            throw LANShareError.alreadyRunning
        }
        stateLock.unlock()

        let bindIP: String
        let interfaceName: String
        if let override = config.bindAddressOverride, !override.isEmpty {
            bindIP = override
            interfaceName = override == "127.0.0.1" ? "lo0" : "custom"
        } else if let iface = Self.discoverLocalInterface() {
            bindIP = iface.ipv4
            interfaceName = iface.name
        } else {
            throw LANShareError.noNetworkInterface
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LANShareError.bindFailed(Self.posixErrorMessage(errno))
        }

        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard Darwin.inet_pton(AF_INET, bindIP, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw LANShareError.bindFailed("Invalid IPv4 bind address: \(bindIP)")
        }

        var bound = false
        if config.preferredPort == 0 {
            addr.sin_port = 0
            bound = Self.bindSocket(fd, addr: &addr)
        } else {
            let startPort = Int(config.preferredPort)
            let endPort = min(65_535, startPort + 19)
            for candidate in startPort...endPort {
                addr.sin_port = UInt16(candidate).bigEndian
                if Self.bindSocket(fd, addr: &addr) {
                    bound = true
                    break
                }
            }
            if !bound {
                addr.sin_port = 0
                bound = Self.bindSocket(fd, addr: &addr)
            }
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &addrLen) == 0
            }
        }
        guard bound, Darwin.listen(fd, 16) == 0, gotName else {
            let message = Self.posixErrorMessage(errno)
            Darwin.close(fd)
            throw LANShareError.bindFailed(message)
        }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let actualPort = UInt16(bigEndian: boundAddr.sin_port)
        guard let url = URL(string: "http://\(bindIP):\(actualPort)/") else {
            Darwin.close(fd)
            throw LANShareError.bindFailed("Failed to construct URL for \(bindIP):\(actualPort)")
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        stateLock.lock()
        publishLock.lock()
        _stopped = false
        _listenFD = fd
        _acceptSource = source
        _boundAddress = url
        _boundInterface = interfaceName
        _boundPort = actualPort
        _peerFailures.removeAll()
        _peerBlockedUntil.removeAll()
        _globalAuthFailures = 0
        _globalBlockedUntil = .distantPast
        let newState = LANShareState.running(address: url, interfaceName: interfaceName)
        _state = newState
        let stateHandler = _stateHandler
        publishLock.unlock()
        stateLock.unlock()

        source.resume()

        if enableNetworkMonitor && interfaceName != "lo0" {
            startNetworkMonitor(expectedIP: bindIP)
        }

        stateHandler?(newState)
        return url
    }

    /// Stops the server, revokes all active client connections, cancels network monitoring,
    /// and deletes all uncommitted staged upload files.
    public func stop(reason: LANShareStopReason = .userRequested) {
        stateLock.lock()
        let wasRunning: Bool
        if case .running = _state {
            wasRunning = true
        } else {
            wasRunning = false
        }
        let source = _acceptSource
        _acceptSource = nil
        _listenFD = -1
        let monitor = _pathMonitor
        _pathMonitor = nil
        _boundAddress = nil
        _boundInterface = nil
        _boundPort = 0

        publishLock.lock()
        _stopped = true
        let clientsToShutdown = _activeClients
        let stagePathsToClean = _inFlightStagePaths
        _inFlightStagePaths.removeAll()
        publishLock.unlock()

        let nextState = LANShareState.stopped(reason)
        if wasRunning {
            _state = nextState
        }
        let stateHandler = _stateHandler
        stateLock.unlock()

        monitor?.cancel()
        for clientFD in clientsToShutdown {
            Darwin.shutdown(clientFD, SHUT_RDWR)
        }
        source?.cancel()

        // Clean up any uncommitted upload staging files immediately.
        for path in stagePathsToClean {
            _ = Darwin.unlink(path)
        }
        cleanupAllStageFilesInRoot()

        if wasRunning {
            stateHandler?(nextState)
        }
    }

    /// Called automatically on network drop or externally when the host observes connectivity loss.
    public func handleNetworkLost() {
        stop(reason: .networkLost)
    }

    /// Registers a temporary/staged upload file path so `stop()` or `handleNetworkLost()`
    /// immediately unlinks it if the session terminates before publication.
    internal func registerInFlightStageFile(at path: String) {
        publishLock.lock()
        _inFlightStagePaths.insert(path)
        publishLock.unlock()
    }

    private func unregisterInFlightStageFile(at path: String) {
        publishLock.lock()
        _inFlightStagePaths.remove(path)
        publishLock.unlock()
    }

    private func startNetworkMonitor(expectedIP: String) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            guard self.isRunning else { return }
            if path.status != .satisfied {
                self.handleNetworkLost()
                return
            }
            // If the bound interface's IPv4 disappeared (e.g. Wi-Fi switched or disconnected), revoke session.
            if let current = Self.discoverLocalInterface(), current.ipv4 == expectedIP {
                return
            }
            self.handleNetworkLost()
        }
        stateLock.lock()
        _pathMonitor = monitor
        stateLock.unlock()
        monitor.start(queue: monitorQueue)
    }

    // MARK: - Accept Loop

    private func acceptPendingConnections() {
        while true {
            stateLock.lock()
            let listenFD = _listenFD
            stateLock.unlock()
            guard listenFD >= 0 else { return }

            var peer = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &peerLen)
                }
            }
            if client < 0 { return }

            let peerAddress = Self.peerAddressString(&peer)
            let flags = Darwin.fcntl(client, F_GETFL, 0)
            if flags >= 0 {
                _ = Darwin.fcntl(client, F_SETFL, flags & ~O_NONBLOCK)
            }
            var one: Int32 = 1
            _ = Darwin.setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = Darwin.setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = Darwin.setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            if connectionSlots.wait(timeout: .now()) != .success {
                let busy = Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                _ = Self.sendAll(fd: client, data: busy)
                Darwin.close(client)
                continue
            }

            publishLock.lock()
            let stopped = _stopped
            let peerCount = _peerConnectionCounts[peerAddress, default: 0]
            let crowded = !stopped && peerCount >= Self.maxConnectionsPerPeer
            if !stopped && !crowded {
                _activeClients.insert(client)
                _peerConnectionCounts[peerAddress] = peerCount + 1
            }
            publishLock.unlock()

            if stopped || crowded {
                if crowded {
                    let busy = Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    _ = Self.sendAll(fd: client, data: busy)
                }
                Darwin.close(client)
                connectionSlots.signal()
                continue
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    if let self {
                        self.publishLock.lock()
                        self._activeClients.remove(client)
                        let updated = max(0, self._peerConnectionCounts[peerAddress, default: 1] - 1)
                        if updated == 0 {
                            self._peerConnectionCounts.removeValue(forKey: peerAddress)
                        } else {
                            self._peerConnectionCounts[peerAddress] = updated
                        }
                        self.publishLock.unlock()
                    }
                    Darwin.close(client)
                    self?.connectionSlots.signal()
                }
                self?.handleConnection(fd: client, peer: peerAddress)
            }
        }
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(fd: Int32, peer: String) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        let headerDeadline = clock().addingTimeInterval(Self.headerTimeoutSeconds)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            if clock() > headerDeadline || isStopped() { return }
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            buffer.append(chunk, count: n)
            if buffer.count > Self.maxHeaderBytes {
                sendResponse(fd: fd, status: 431, contentType: "text/plain", body: Data("Request too large".utf8), headOnly: false)
                return
            }
            headerEndRange = buffer.range(of: separator)
        }

        guard let headerRange = headerEndRange else { return }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headString = String(data: headerData, encoding: .isoLatin1) else { return }
        let lines = headString.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return }
        let requestLine = firstLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3 else { return }

        let method = String(requestLine[0])
        var target = String(requestLine[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let isHead = method == "HEAD"

        // Authentication & exponential lockout check.
        let authHeader = headers["authorization"]
        let isAuthAttempt = authHeader != nil
        if isAuthAttempt {
            let blockedFor = currentLockoutRemaining(forPeer: peer)
            if blockedFor > 0 {
                sendResponse(
                    fd: fd,
                    status: 429,
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Too many failed authentication attempts.".utf8),
                    headOnly: isHead,
                    extraHeaders: ["Retry-After": String(Int(ceil(blockedFor)))]
                )
                return
            }
        }

        let authorized = verifyBasicAuth(header: authHeader)
        if isAuthAttempt {
            recordAuthOutcome(peer: peer, authorized: authorized)
        }
        if !authorized {
            if isAuthAttempt && wrongPasswordDelay > 0 {
                Thread.sleep(forTimeInterval: wrongPasswordDelay)
            }
            sendResponse(
                fd: fd,
                status: 401,
                contentType: "text/plain; charset=utf-8",
                body: Data("Osmium LAN Share: password required.".utf8),
                headOnly: isHead,
                extraHeaders: ["WWW-Authenticate": "Basic realm=\"Osmium LAN Share\", charset=\"UTF-8\""]
            )
            return
        }

        if method == "PUT" {
            let earlyBody = buffer.subdata(in: headerRange.upperBound..<buffer.endIndex)
            handleUpload(fd: fd, target: target, headers: headers, earlyBody: earlyBody)
            return
        }

        if method == "GET" && target.hasPrefix("/upload/") {
            handleUploadPreflight(fd: fd, target: target, headers: headers)
            return
        }

        guard method == "GET" || isHead else {
            sendResponse(
                fd: fd,
                status: 405,
                contentType: "text/plain",
                body: Data("Method Not Allowed".utf8),
                headOnly: false,
                extraHeaders: ["Allow": "GET, HEAD, PUT"]
            )
            return
        }

        var query = ""
        if let qIndex = target.firstIndex(of: "?") {
            query = String(target[target.index(after: qIndex)...])
            target = String(target[..<qIndex])
        }

        if target == "/" || target == "/browse" {
            sendResponse(
                fd: fd,
                status: 302,
                contentType: "text/plain",
                body: Data(),
                headOnly: isHead,
                extraHeaders: ["Location": "/browse/"]
            )
            emitLog(method: method, target: target, status: 302, bytes: 0)
            return
        }

        let route: String?
        if target.hasPrefix("/browse/") {
            route = "/browse/"
        } else if target.hasPrefix("/file/") {
            route = "/file/"
        } else {
            route = nil
        }

        guard let matchedRoute = route,
              let components = LANShareSupport.parsePathComponents(String(target.dropFirst(matchedRoute.count)))
        else {
            sendErrorPage(fd: fd, status: 404, message: "Not found.", headOnly: isHead)
            emitLog(method: method, target: target, status: 404, bytes: 0)
            return
        }

        if matchedRoute == "/browse/" {
            serveDirectory(fd: fd, components: components, headOnly: isHead, method: method, target: target)
        } else {
            let forceDownload = query.split(separator: "&").contains("dl=1")
            serveFile(
                fd: fd,
                components: components,
                forceDownload: forceDownload,
                rangeHeader: headers["range"],
                headOnly: isHead,
                method: method,
                target: target
            )
        }
    }

    // MARK: - Auth & Lockout

    public func verifyBasicAuth(header: String?) -> Bool {
        guard let header, header.lowercased().hasPrefix("basic ") else { return false }
        let encoded = String(header.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard let decoded = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
            return false
        }
        return LANShareSupport.constantTimeEqual(decoded, expectedAuthData)
    }

    public func currentLockoutRemaining(forPeer peer: String) -> TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = clock()
        let peerUntil = _peerBlockedUntil[peer] ?? .distantPast
        let blockedUntil = max(_globalBlockedUntil, peerUntil)
        return max(0, blockedUntil.timeIntervalSince(now))
    }

    public func recordAuthOutcome(peer: String, authorized: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if authorized {
            _globalAuthFailures = 0
            _peerFailures.removeValue(forKey: peer)
            _peerBlockedUntil.removeValue(forKey: peer)
            return
        }
        if _peerFailures.count >= 256 && _peerFailures[peer] == nil {
            _peerFailures.removeAll()
            _peerBlockedUntil.removeAll()
        }
        let failures = _peerFailures[peer, default: 0] + 1
        _peerFailures[peer] = failures
        let now = clock()
        let peerLockout = LANShareSupport.authLockout(failures: failures)
        if peerLockout > 0 {
            _peerBlockedUntil[peer] = now.addingTimeInterval(peerLockout)
        }
        _globalAuthFailures += 1
        let globalLockout = LANShareSupport.authLockoutGlobal(failures: _globalAuthFailures)
        if globalLockout > 0 {
            _globalBlockedUntil = now.addingTimeInterval(globalLockout)
        }
    }

    // MARK: - Descriptor-Pinned Path Resolution (No Symlink Escape)

    private struct ResolvedFileHandle {
        let fd: Int32
        let statInfo: stat
        let fullPath: String
    }

    private func openPinnedDirectory(components: [String]) -> ResolvedFileHandle? {
        guard let root = resolveBaseDirectory(components: components) else { return nil }
        var dirFD = Darwin.open(root.basePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        var currentPath = root.basePath

        for component in root.remaining {
            let nextFD = Darwin.openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(dirFD)
            guard nextFD >= 0 else { return nil }
            dirFD = nextFD
            currentPath = (currentPath as NSString).appendingPathComponent(component)
        }

        var st = stat()
        guard Darwin.fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              isPathInsideSharedRoots(currentPath)
        else {
            Darwin.close(dirFD)
            return nil
        }
        return ResolvedFileHandle(fd: dirFD, statInfo: st, fullPath: currentPath)
    }

    private func openPinnedRegularFile(components: [String]) -> ResolvedFileHandle? {
        guard let leaf = components.last else { return nil }
        let parentComponents = Array(components.dropLast())
        guard let parent = openPinnedDirectory(components: parentComponents) else { return nil }
        defer { Darwin.close(parent.fd) }

        let fileFD = Darwin.openat(parent.fd, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        var st = stat()
        let fullPath = (parent.fullPath as NSString).appendingPathComponent(leaf)
        guard Darwin.fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              isPathInsideSharedRoots(fullPath)
        else {
            Darwin.close(fileFD)
            return nil
        }
        return ResolvedFileHandle(fd: fileFD, statInfo: st, fullPath: fullPath)
    }

    private func resolveBaseDirectory(components: [String]) -> (basePath: String, remaining: [String])? {
        if !rootEntriesByName.isEmpty, let first = components.first {
            guard let entry = rootEntriesByName[first] else { return nil }
            return (Self.canonicalRealPath(entry.path), Array(components.dropFirst()))
        }
        return (rootCanonicalPath, components)
    }

    public func isPathInsideSharedRoots(_ path: String) -> Bool {
        let canonical = Self.canonicalRealPath(path)
        for root in sharedCanonicalRoots {
            if canonical == root { return true }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if canonical.hasPrefix(prefix) { return true }
        }
        return false
    }

    // MARK: - Directory & File Serving

    private func serveDirectory(fd: Int32, components: [String], headOnly: Bool, method: String, target: String) {
        if let dir = openPinnedDirectory(components: components) {
            defer { Darwin.close(dir.fd) }
            let html = renderDirectoryHTML(dirFD: dir.fd, dirPath: dir.fullPath, components: components)
            let body = Data(html.utf8)
            sendResponse(
                fd: fd,
                status: 200,
                contentType: "text/html; charset=utf-8",
                body: body,
                headOnly: headOnly,
                extraHeaders: [
                    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'"
                ]
            )
            emitLog(method: method, target: target, status: 200, bytes: headOnly ? 0 : UInt64(body.count))
            return
        }

        // If target is actually a regular file, redirect `/browse/<file>` -> `/file/<file>`.
        if let file = openPinnedRegularFile(components: components) {
            Darwin.close(file.fd)
            sendResponse(
                fd: fd,
                status: 302,
                contentType: "text/plain",
                body: Data(),
                headOnly: headOnly,
                extraHeaders: ["Location": "/file/\(LANShareSupport.encodePath(components))"]
            )
            emitLog(method: method, target: target, status: 302, bytes: 0)
            return
        }

        sendErrorPage(fd: fd, status: 404, message: "Not found.", headOnly: headOnly)
        emitLog(method: method, target: target, status: 404, bytes: 0)
    }

    private func serveFile(
        fd: Int32,
        components: [String],
        forceDownload: Bool,
        rangeHeader: String?,
        headOnly: Bool,
        method: String,
        target: String
    ) {
        guard let resolved = openPinnedRegularFile(components: components) else {
            sendErrorPage(fd: fd, status: 404, message: "Not found.", headOnly: headOnly)
            emitLog(method: method, target: target, status: 404, bytes: 0)
            return
        }
        defer { Darwin.close(resolved.fd) }

        let size = UInt64(max(0, resolved.statInfo.st_size))
        var start: UInt64 = 0
        var last: UInt64 = size > 0 ? size - 1 : 0
        var isPartial = false

        if let rangeHeader, size > 0 {
            switch LANShareSupport.parseRange(header: rangeHeader, fileSize: size) {
            case .none:
                start = 0
                last = size - 1
            case .unsatisfiable:
                sendResponse(
                    fd: fd,
                    status: 416,
                    contentType: "text/plain",
                    body: Data(),
                    headOnly: headOnly,
                    extraHeaders: ["Content-Range": "bytes */\(size)"]
                )
                emitLog(method: method, target: target, status: 416, bytes: 0)
                return
            case .partial(let s, let l):
                start = s
                last = l
                isPartial = true
            }
        }

        let name = (resolved.fullPath as NSString).lastPathComponent
        let utType = UTType(filenameExtension: (name as NSString).pathExtension)
        var mime = utType?.preferredMIMEType ?? "application/octet-stream"
        let isSafeMedia = (mime.hasPrefix("image/") && mime != "image/svg+xml")
            || mime.hasPrefix("video/")
            || mime.hasPrefix("audio/")
            || mime == "application/pdf"
        let isText = !isSafeMedia && (utType?.conforms(to: .text) ?? false)
        let inlineView = !forceDownload && (isSafeMedia || isText)
        if isText { mime = "text/plain; charset=utf-8" }
        if !inlineView && !isText && !isSafeMedia { mime = "application/octet-stream" }

        let contentLength: UInt64 = size > 0 ? (last - start + 1) : 0
        var extra: [String: String] = [
            "Accept-Ranges": "bytes",
            "Content-Disposition": Self.contentDisposition(inlineView ? "inline" : "attachment", filename: name)
        ]
        if mime != "application/pdf" {
            extra["Content-Security-Policy"] = "sandbox; default-src 'none'; img-src 'self'; media-src 'self'"
        }
        if isPartial {
            extra["Content-Range"] = "bytes \(start)-\(last)/\(size)"
        }

        let status = isPartial ? 206 : 200
        let headerString = Self.buildHTTPHeaders(status: status, contentType: mime, contentLength: contentLength, extraHeaders: extra)
        guard Self.sendAll(fd: fd, data: Data(headerString.utf8)) else { return }
        if headOnly || contentLength == 0 {
            emitLog(method: method, target: target, status: status, bytes: 0)
            return
        }

        var buffer = [UInt8](repeating: 0, count: Self.ioChunkSize)
        var offset = start
        var remaining = contentLength
        var sentTotal: UInt64 = 0

        while remaining > 0 && !isStopped() {
            let want = Int(min(UInt64(Self.ioChunkSize), remaining))
            let n = buffer.withUnsafeMutableBytes { raw in
                Darwin.pread(resolved.fd, raw.baseAddress, want, off_t(offset))
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            let ok = buffer.withUnsafeBytes { raw in
                Self.sendBytes(fd: fd, base: raw.baseAddress!, count: n)
            }
            if !ok { break }
            offset += UInt64(n)
            remaining -= UInt64(n)
            sentTotal += UInt64(n)
        }

        publishLock.lock()
        _bytesSent += sentTotal
        publishLock.unlock()
        emitLog(method: method, target: target, status: status, bytes: sentTotal)
    }

    // MARK: - Uploads (Default OFF, Staging + Non-Overwriting Publish)

    public struct UploadValidationOutcome: Sendable, Equatable {
        public let statusCode: Int
        public let message: String
        public let directoryPath: String?
        public let filename: String?
        public let replaceRequested: Bool
    }

    public func validateUploadRequest(
        target: String,
        declaredLength: UInt64,
        headers: [String: String],
        availableFreeBytes: UInt64? = nil
    ) -> UploadValidationOutcome {
        let cleanTarget: String
        if let q = target.firstIndex(of: "?") {
            cleanTarget = String(target[..<q])
        } else {
            cleanTarget = target
        }

        publishLock.lock()
        let uploadsAllowed = _allowUploads
        let replaceAllowed = _replaceExisting
        let stopped = _stopped
        publishLock.unlock()

        if stopped {
            return UploadValidationOutcome(statusCode: 503, message: "Session stopped.", directoryPath: nil, filename: nil, replaceRequested: false)
        }
        guard uploadsAllowed else {
            return UploadValidationOutcome(statusCode: 403, message: "Uploads are off.", directoryPath: nil, filename: nil, replaceRequested: false)
        }

        let hasUploadHeader = headers["x-osmium-upload"] == "1" || headers["x-wq-upload"] == "1"
        guard hasUploadHeader, cleanTarget.hasPrefix("/upload/") else {
            return UploadValidationOutcome(statusCode: 403, message: "Forbidden", directoryPath: nil, filename: nil, replaceRequested: false)
        }

        let replaceRequested = headers["x-osmium-replace"] == "1" || headers["x-wq-replace"] == "1"
        if replaceRequested && !replaceAllowed {
            return UploadValidationOutcome(statusCode: 403, message: "Replace Existing Files is off.", directoryPath: nil, filename: nil, replaceRequested: true)
        }

        guard let components = LANShareSupport.parsePathComponents(String(cleanTarget.dropFirst(8))),
              let name = components.last,
              !name.isEmpty,
              name.utf8.count <= 255
        else {
            return UploadValidationOutcome(statusCode: 400, message: "Invalid upload path or filename.", directoryPath: nil, filename: nil, replaceRequested: replaceRequested)
        }

        let dirComponents = Array(components.dropLast())
        if dirComponents.isEmpty && !rootEntriesByName.isEmpty {
            return UploadValidationOutcome(statusCode: 404, message: "Cannot upload into virtual container root.", directoryPath: nil, filename: nil, replaceRequested: replaceRequested)
        }

        guard let resolvedDir = openPinnedDirectory(components: dirComponents) else {
            return UploadValidationOutcome(statusCode: 404, message: "Target folder not found.", directoryPath: nil, filename: nil, replaceRequested: replaceRequested)
        }
        let dirPath = resolvedDir.fullPath
        Darwin.close(resolvedDir.fd)

        if declaredLength > UInt64(Int64.max) {
            return UploadValidationOutcome(statusCode: 400, message: "Bad Request", directoryPath: nil, filename: nil, replaceRequested: replaceRequested)
        }

        let freeBytes = availableFreeBytes ?? Self.temporaryVolumeAvailableBytes()
        if let freeBytes {
            let unreserved = LANShareSpaceReservationPool.shared.unreservedAvailable(from: freeBytes)
            if !LANShareSupport.uploadFits(length: declaredLength, available: unreserved) {
                return UploadValidationOutcome(statusCode: 507, message: "Not enough space on this device.", directoryPath: nil, filename: nil, replaceRequested: replaceRequested)
            }
        }

        return UploadValidationOutcome(
            statusCode: 0,
            message: "OK",
            directoryPath: dirPath,
            filename: name,
            replaceRequested: replaceRequested
        )
    }

    private func handleUploadPreflight(fd: Int32, target: String, headers: [String: String]) {
        let sizeHeader = headers["x-osmium-size"] ?? headers["x-wq-size"]
        guard let declared = LANShareSupport.parseStrictUnsigned(sizeHeader) else {
            sendResponse(fd: fd, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8), headOnly: false)
            return
        }
        let check = validateUploadRequest(target: target, declaredLength: declared, headers: headers)
        let status = check.statusCode == 0 ? 200 : check.statusCode
        sendResponse(fd: fd, status: status, contentType: "text/plain; charset=utf-8", body: Data(check.message.utf8), headOnly: false)
        emitLog(method: "GET", target: target, status: status, bytes: 0)
    }

    private func handleUpload(fd: Int32, target: String, headers: [String: String], earlyBody: Data) {
        publishLock.lock()
        _activeUploads += 1
        publishLock.unlock()
        defer {
            publishLock.lock()
            _activeUploads = max(0, _activeUploads - 1)
            publishLock.unlock()
        }

        guard let lengthHeader = headers["content-length"], headers["transfer-encoding"] == nil else {
            sendResponse(fd: fd, status: 411, contentType: "text/plain; charset=utf-8", body: Data("Length Required".utf8), headOnly: false)
            return
        }
        guard let declared = LANShareSupport.parseStrictUnsigned(lengthHeader), declared <= UInt64(Int64.max) else {
            sendResponse(fd: fd, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8), headOnly: false)
            return
        }

        let unread = declared - min(UInt64(earlyBody.count), declared)
        let check = validateUploadRequest(target: target, declaredLength: declared, headers: headers)
        if check.statusCode != 0 {
            sendResponse(fd: fd, status: check.statusCode, contentType: "text/plain; charset=utf-8", body: Data(check.message.utf8), headOnly: false)
            discardBody(fd: fd, remaining: unread)
            emitLog(method: "PUT", target: target, status: check.statusCode, bytes: 0)
            return
        }

        guard let dirPath = check.directoryPath, let wantedName = check.filename else {
            sendResponse(fd: fd, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8), headOnly: false)
            discardBody(fd: fd, remaining: unread)
            return
        }

        let freeBytes = Self.temporaryVolumeAvailableBytes()
        let reservation: UInt64 = declared > UInt64.max / 2 ? UInt64.max : declared * 2
        if let freeBytes, !LANShareSpaceReservationPool.shared.reserve(length: declared, reservation: reservation, available: freeBytes) {
            sendResponse(fd: fd, status: 507, contentType: "text/plain; charset=utf-8", body: Data("Not enough space on this device.".utf8), headOnly: false)
            discardBody(fd: fd, remaining: unread)
            return
        }
        let lease = LANShareSpaceLease(bytes: freeBytes != nil ? reservation : 0)
        defer { _ = lease }

        if headers["expect"]?.lowercased() == "100-continue" {
            _ = Self.sendAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        let stageName = LANShareSupport.stagePrefix + UUID().uuidString
        let stagePath = (dirPath as NSString).appendingPathComponent(stageName)
        let outFD = Darwin.open(stagePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard outFD >= 0 else {
            sendResponse(fd: fd, status: 500, contentType: "text/plain; charset=utf-8", body: Data(Self.posixErrorMessage(errno).utf8), headOnly: false)
            discardBody(fd: fd, remaining: unread)
            return
        }
        registerInFlightStageFile(at: stagePath)

        var ok = true
        var writeErr: Int32 = 0
        var remaining = declared
        var receivedTotal: UInt64 = 0

        let firstCount = Int(min(UInt64(earlyBody.count), remaining))
        if firstCount > 0 {
            let wrote = earlyBody.withUnsafeBytes { raw in
                Self.writeAll(fd: outFD, base: raw.baseAddress!, count: firstCount)
            }
            if !wrote {
                ok = false
                writeErr = errno
            } else {
                remaining -= UInt64(firstCount)
                receivedTotal += UInt64(firstCount)
            }
        }

        var chunk = [UInt8](repeating: 0, count: Self.ioChunkSize)
        while ok && remaining > 0 && !isStopped() {
            let want = Int(min(UInt64(Self.ioChunkSize), remaining))
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, want, 0)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                ok = false
                break
            }
            let wrote = chunk.withUnsafeBytes { raw in
                Self.writeAll(fd: outFD, base: raw.baseAddress!, count: n)
            }
            if !wrote {
                ok = false
                writeErr = errno
                break
            }
            remaining -= UInt64(n)
            receivedTotal += UInt64(n)
        }

        if ok && remaining == 0 && !isStopped() {
            _ = Darwin.fsync(outFD)
        }
        Darwin.close(outFD)

        if !ok || remaining > 0 || isStopped() {
            _ = Darwin.unlink(stagePath)
            unregisterInFlightStageFile(at: stagePath)
            if writeErr == ENOSPC {
                sendResponse(fd: fd, status: 507, contentType: "text/plain; charset=utf-8", body: Data("Not enough space on this device.".utf8), headOnly: false)
            } else if writeErr != 0 {
                sendResponse(fd: fd, status: 500, contentType: "text/plain; charset=utf-8", body: Data(Self.posixErrorMessage(writeErr).utf8), headOnly: false)
            }
            if writeErr != 0 && !isStopped() {
                discardBody(fd: fd, remaining: remaining)
            }
            return
        }

        // Publish: replace existing ONLY when explicitly permitted & requested & regular file.
        if check.replaceRequested {
            publishLock.lock()
            let permitted = !_stopped && _allowUploads && _replaceExisting
            publishLock.unlock()
            if !permitted {
                _ = Darwin.unlink(stagePath)
                unregisterInFlightStageFile(at: stagePath)
                if !isStopped() {
                    sendResponse(fd: fd, status: 403, contentType: "text/plain; charset=utf-8", body: Data("Replace Existing Files is off.".utf8), headOnly: false)
                }
                return
            }

            let targetPath = (dirPath as NSString).appendingPathComponent(wantedName)
            var existingStat = stat()
            if Darwin.lstat(targetPath, &existingStat) == 0 && (existingStat.st_mode & S_IFMT) == S_IFREG {
                do {
                    try onBeforeReplace?(URL(fileURLWithPath: targetPath))
                } catch {
                    _ = Darwin.unlink(stagePath)
                    unregisterInFlightStageFile(at: stagePath)
                    sendResponse(fd: fd, status: 500, contentType: "text/plain; charset=utf-8", body: Data("Backup before replace failed.".utf8), headOnly: false)
                    return
                }
                publishLock.lock()
                let stillPermitted = !_stopped && _allowUploads && _replaceExisting
                let renamed = stillPermitted && (Darwin.rename(stagePath, targetPath) == 0)
                publishLock.unlock()
                unregisterInFlightStageFile(at: stagePath)
                if renamed {
                    finishUploadSuccess(fd: fd, target: target, finalName: wantedName, replaced: true, bytes: receivedTotal)
                    return
                }
                _ = Darwin.unlink(stagePath)
                if !isStopped() {
                    sendResponse(fd: fd, status: 500, contentType: "text/plain; charset=utf-8", body: Data("Failed to replace existing file.".utf8), headOnly: false)
                }
                return
            }
        }

        // Default non-overwriting publish: atomic hardlink (`link` fails with EEXIST if taken) + unlink stage.
        let nsName = wantedName as NSString
        let ext = nsName.pathExtension
        let rawBase = nsName.deletingPathExtension
        let base = rawBase.isEmpty ? wantedName : rawBase
        let effectiveExt = rawBase.isEmpty ? "" : ext

        var publishedName: String?
        for attempt in 1...1000 {
            if isStopped() { break }
            let candidate: String
            if attempt == 1 {
                candidate = wantedName
            } else if attempt < 1000 {
                candidate = LANShareSupport.uploadCandidateName(base: base, ext: effectiveExt, suffix: " \(attempt)")
            } else {
                let randomTag = String(UUID().uuidString.prefix(8))
                candidate = LANShareSupport.uploadCandidateName(base: base, ext: effectiveExt, suffix: " \(randomTag)")
            }

            let destinationPath = (dirPath as NSString).appendingPathComponent(candidate)
            publishLock.lock()
            let permitted = !_stopped && _allowUploads
            var linked = false
            var linkErr: Int32 = 0
            if permitted {
                if Darwin.link(stagePath, destinationPath) == 0 {
                    linked = true
                } else {
                    linkErr = errno
                }
            }
            publishLock.unlock()

            if linked {
                _ = Darwin.unlink(stagePath)
                unregisterInFlightStageFile(at: stagePath)
                publishedName = candidate
                break
            }
            if !permitted || linkErr != EEXIST {
                break
            }
        }

        guard let finalName = publishedName else {
            _ = Darwin.unlink(stagePath)
            unregisterInFlightStageFile(at: stagePath)
            if !isStopped() {
                sendResponse(fd: fd, status: 500, contentType: "text/plain; charset=utf-8", body: Data("Upload failed.".utf8), headOnly: false)
            }
            return
        }

        finishUploadSuccess(fd: fd, target: target, finalName: finalName, replaced: false, bytes: receivedTotal)
    }

    private func finishUploadSuccess(fd: Int32, target: String, finalName: String, replaced: Bool, bytes: UInt64) {
        publishLock.lock()
        _bytesReceived += bytes
        publishLock.unlock()

        let payload: [String: Any] = ["name": finalName, "replaced": replaced]
        let json = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        sendResponse(fd: fd, status: 201, contentType: "application/json", body: json, headOnly: false)
        emitLog(method: "PUT", target: target, status: 201, bytes: bytes)
    }

    private func discardBody(fd: Int32, remaining: UInt64) {
        var left = remaining
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while left > 0 && !isStopped() {
            let want = Int(min(UInt64(chunk.count), left))
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, want, 0)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            left -= UInt64(n)
        }
    }

    private func cleanupAllStageFilesInRoot() {
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: rootCanonicalPath, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return
        }
        for case let url as URL in enumerator {
            if LANShareSupport.isStageName(url.lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Minimal HTML Directory Page (Browser Interface)

    private func renderDirectoryHTML(dirFD: Int32, dirPath: String, components: [String]) -> String {
        let title = components.last ?? config.title
        let uploadsEnabled = allowUploads
        let names = Self.directoryEntryNames(dirFD: dirFD)
            .filter { !LANShareSupport.isStageName($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        var rows = ""
        for name in names {
            var st = stat()
            guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK { continue }
            let encodedRel = LANShareSupport.encodePath(components + [name])
            let escapedName = LANShareSupport.htmlEscape(name)
            if mode == S_IFDIR {
                rows += "<li><a href=\"/browse/\(encodedRel)/\">\(escapedName)/</a></li>"
            } else if mode == S_IFREG {
                rows += "<li><a href=\"/file/\(encodedRel)\">\(escapedName)</a> (\(st.st_size) B) <a href=\"/file/\(encodedRel)?dl=1\">[Download]</a></li>"
            }
        }

        let modeLabel = uploadsEnabled ? "UPLOADS ON" : "READ-ONLY"
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="robots" content="noindex">
        <title>\(LANShareSupport.htmlEscape(title)) · Osmium</title></head>
        <body><h1>\(LANShareSupport.htmlEscape(title))</h1>
        <p>OSMIUM LAN SHARE · \(modeLabel) · HTTP (unencrypted local network)</p>
        <ul>\(rows)</ul></body></html>
        """
    }

    // MARK: - HTTP Response Helpers

    private func sendResponse(
        fd: Int32,
        status: Int,
        contentType: String,
        body: Data,
        headOnly: Bool,
        extraHeaders: [String: String] = [:]
    ) {
        let headerString = Self.buildHTTPHeaders(
            status: status,
            contentType: contentType,
            contentLength: UInt64(body.count),
            extraHeaders: extraHeaders
        )
        guard Self.sendAll(fd: fd, data: Data(headerString.utf8)) else { return }
        if !headOnly && !body.isEmpty {
            _ = Self.sendAll(fd: fd, data: body)
        }
    }

    private func sendErrorPage(fd: Int32, status: Int, message: String, headOnly: Bool) {
        let body = Data("<!doctype html><html><meta charset=\"utf-8\"><body><p>\(LANShareSupport.htmlEscape(message))</p></body></html>".utf8)
        sendResponse(
            fd: fd,
            status: status,
            contentType: "text/html; charset=utf-8",
            body: body,
            headOnly: headOnly,
            extraHeaders: ["Content-Security-Policy": "default-src 'none'"]
        )
    }

    private static func buildHTTPHeaders(
        status: Int,
        contentType: String,
        contentLength: UInt64,
        extraHeaders: [String: String]
    ) -> String {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 201: reason = "Created"
        case 206: reason = "Partial Content"
        case 302: reason = "Found"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 409: reason = "Conflict"
        case 411: reason = "Length Required"
        case 416: reason = "Range Not Satisfiable"
        case 429: reason = "Too Many Requests"
        case 431: reason = "Request Header Fields Too Large"
        case 503: reason = "Service Unavailable"
        case 507: reason = "Insufficient Storage"
        default: reason = "Internal Server Error"
        }

        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)",
            "Connection: close",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer",
            "X-Frame-Options: DENY"
        ]
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private static func contentDisposition(_ kind: String, filename: String) -> String {
        var ascii = ""
        for scalar in filename.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value < 0x7f && scalar != "\"" && scalar != "\\" {
                ascii.unicodeScalars.append(scalar)
            } else {
                ascii.append("_")
            }
        }
        return "\(kind); filename=\"\(ascii)\"; filename*=UTF-8''\(LANShareSupport.encodePathComponent(filename))"
    }

    // MARK: - Low-level POSIX Utilities

    private func isStopped() -> Bool {
        publishLock.lock()
        defer { publishLock.unlock() }
        return _stopped
    }

    private func emitLog(method: String, target: String, status: Int, bytes: UInt64) {
        stateLock.lock()
        let handler = _requestHandler
        stateLock.unlock()
        guard let handler else { return }
        let entry = LANShareRequestLogEntry(
            timestamp: clock(),
            method: method,
            target: target.removingPercentEncoding ?? target,
            statusCode: status,
            bytesTransferred: bytes
        )
        handler(entry)
    }

    private static func bindSocket(_ fd: Int32, addr: inout sockaddr_in) -> Bool {
        withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private static func sendAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return sendBytes(fd: fd, base: base, count: data.count)
        }
    }

    private static func sendBytes(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.send(fd, base.advanced(by: offset), count - offset, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    private static func peerAddressString(_ peer: inout sockaddr_storage) -> String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if peer.ss_family == sa_family_t(AF_INET) {
            var sin = sockaddr_in()
            memcpy(&sin, &peer, MemoryLayout<sockaddr_in>.size)
            var addr = sin.sin_addr
            if Darwin.inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil {
                return String(cString: buf)
            }
        } else if peer.ss_family == sa_family_t(AF_INET6) {
            var sin6 = sockaddr_in6()
            memcpy(&sin6, &peer, MemoryLayout<sockaddr_in6>.size)
            var addr = sin6.sin6_addr
            if Darwin.inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil {
                return String(cString: buf)
            }
        }
        return "?"
    }

    private static func directoryEntryNames(dirFD: Int32) -> [String] {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else { return [] }
        guard let stream = Darwin.fdopendir(dupFD) else {
            Darwin.close(dupFD)
            return []
        }
        defer { Darwin.closedir(stream) }
        Darwin.rewinddir(stream)
        var names: [String] = []
        while let entry = Darwin.readdir(stream) {
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }

    private static func temporaryVolumeAvailableBytes() -> UInt64? {
        var fs = statfs()
        let path = NSTemporaryDirectory()
        // Unqualified: `Darwin.statfs` resolves to `struct statfs`, not `statfs(2)`.
        let ok = path.withCString { statfs($0, &fs) == 0 }
        guard ok else { return nil }
        return UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
    }

    private static func canonicalRealPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved: String
        if let real = path.withCString({ Darwin.realpath($0, &buffer) }) {
            resolved = String(cString: real)
        } else {
            resolved = URL(fileURLWithPath: path).standardizedFileURL.path
        }
        if resolved.hasPrefix("/var/") {
            return "/private" + resolved
        }
        return resolved
    }

    private static func posixErrorMessage(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}
