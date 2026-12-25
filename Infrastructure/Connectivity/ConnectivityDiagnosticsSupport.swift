// SPDX-License-Identifier: GPL-3.0-only
// Support layer for the E3 diagnostics surface: log redaction, interface enumeration,
// weak-symbol lookups and real socket / datagram probes. Every probe reports what it
// actually observed; a missing implementation is recorded as "no result", never as success.

import Darwin
import Foundation
import Network

// MARK: - Log redaction

/// Removes pairing codes, tokens, identity identifiers and full private paths from any
/// text that can leave the process through the session log, the clipboard or a share sheet.
public enum ConnectivityLogRedactor {
    private static func replace(_ text: String, pattern: String, template: String, caseInsensitive: Bool) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: caseInsensitive ? [.caseInsensitive] : []
        ) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    /// Collapses an absolute path to `[path]/<last component>` so container roots never leak.
    public static func redactPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return trimmed }
        let leaf = (trimmed as NSString).lastPathComponent
        return leaf.isEmpty ? "[path]" : "[path]/\(leaf)"
    }

    public static func redact(_ text: String) -> String {
        var value = text

        // Key/value secrets: pairing codes, tokens, passwords, IRK material, device identifiers.
        value = replace(
            value,
            pattern: #"(?i)\b(pin|passcode|pairing[ _-]?code|verification[ _-]?code|token|password|passwd|secret|irk|hostaltirkhex|udid|serial|deviceid)\b\s*[:=]\s*"?([^\s",;]+)"?"#,
            template: "$1=[redacted]",
            caseInsensitive: true
        )

        // Long hexadecimal and base64-looking blobs (tokens, digests of private material).
        value = replace(value, pattern: #"\b[0-9A-Fa-f]{32,}\b"#, template: "[hex]", caseInsensitive: false)
        value = replace(value, pattern: #"\b[A-Za-z0-9+/]{40,}={0,2}\b"#, template: "[token]", caseInsensitive: false)

        // UUID / UDID shaped identifiers.
        value = replace(
            value,
            pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#,
            template: "[id]",
            caseInsensitive: false
        )

        // Full absolute paths of private containers.
        value = replace(
            value,
            pattern: #"(/private)?(/var|/Users|/Library|/System|/Applications|/tmp)(/[^\s"',;)]*)+"#,
            template: "[path]",
            caseInsensitive: false
        )
        return value
    }
}

// MARK: - Probe plumbing

/// One-shot gate: the first caller wins. Safe from any thread and any context.
final class ConnectivityProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if settled { return false }
        settled = true
        return true
    }
}

/// Holds the `NWConnection` so it can be captured by `@Sendable` callbacks.
private final class ConnectivityConnectionBox: @unchecked Sendable {
    let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func cancel() {
        connection.cancel()
    }
}

// MARK: - Interface enumeration

public struct ConnectivityInterfaceRecord: Sendable, Equatable, Hashable, Identifiable {
    public let name: String
    public let address: String
    public let isLoopback: Bool
    public let isUp: Bool
    public let isHotspot: Bool

    public var id: String { "\(name)|\(address)" }

    public init(name: String, address: String, isLoopback: Bool, isUp: Bool, isHotspot: Bool) {
        self.name = name
        self.address = address
        self.isLoopback = isLoopback
        self.isUp = isUp
        self.isHotspot = isHotspot
    }
}

public enum ConnectivityInterfaceScanner {
    /// Real `getifaddrs` enumeration of IPv4 interfaces.
    public static func ipv4Interfaces() -> [ConnectivityInterfaceRecord] {
        var result: [ConnectivityInterfaceRecord] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&head) == 0, let first = head else { return result }
        defer { Darwin.freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            let name = String(cString: current.pointee.ifa_name)

            var sin = sockaddr_in()
            memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var address = sin.sin_addr
            guard Darwin.inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }

            result.append(
                ConnectivityInterfaceRecord(
                    name: name,
                    address: String(cString: buffer),
                    isLoopback: (flags & IFF_LOOPBACK) != 0 || name.hasPrefix("lo"),
                    isUp: (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0,
                    isHotspot: name.hasPrefix("bridge") || name.hasPrefix("ap")
                )
            )
        }
        return result.sorted { $0.name < $1.name }
    }

    public static func activeNonLoopbackAddresses() -> [String] {
        ipv4Interfaces()
            .filter { !$0.isLoopback && $0.isUp && !$0.address.hasPrefix("169.254.") }
            .map(\.address)
    }
}

// MARK: - Weak symbol lookups

public enum ConnectivitySymbolProbe {
    private static var defaultHandle: UnsafeMutableRawPointer? {
        // RTLD_DEFAULT on Apple platforms is (void *)-2.
        UnsafeMutableRawPointer(bitPattern: -2)
    }

    /// Resolves a symbol in the process image or in an explicitly loaded framework.
    /// A missing symbol is reported as absent; nothing is ever invoked here.
    public static func resolve(_ symbol: String, image: String? = nil) -> UnsafeMutableRawPointer? {
        if let image {
            guard let handle = dlopen(image, RTLD_NOW) else { return nil }
            return dlsym(handle, symbol)
        }
        guard let handle = defaultHandle else { return nil }
        return dlsym(handle, symbol)
    }

    public static func isPresent(_ symbol: String, image: String? = nil) -> Bool {
        resolve(symbol, image: image) != nil
    }
}

// MARK: - Probe runner

/// Real probes for the advanced diagnostics matrix. Every entry point either observes the
/// target or reports the concrete reason it could not.
public enum ConnectivityProbeRunner {
    private static let pollSliceMilliseconds: Int32 = 200

    // MARK: TCP / UDP over Network.framework

    public struct Request: Sendable, Equatable, Hashable {
        public enum Payload: Sendable, Equatable, Hashable {
            case none
            case data(Data)
            /// Reads up to `maxBytes` after connecting and reports what arrived.
            case readGreeting(maxBytes: Int)
        }

        public let host: String
        public let port: UInt16
        public let isUDP: Bool
        public let allowsLoopback: Bool
        public let timeoutSeconds: TimeInterval
        public let payload: Payload

        public init(
            host: String,
            port: UInt16,
            isUDP: Bool = false,
            allowsLoopback: Bool = true,
            timeoutSeconds: TimeInterval = 1.2,
            payload: Payload = .none
        ) {
            self.host = host
            self.port = port
            self.isUDP = isUDP
            self.allowsLoopback = allowsLoopback
            self.timeoutSeconds = timeoutSeconds
            self.payload = payload
        }
    }

    public static func run(_ request: Request) async -> ConnectivityProbeRawResult {
        guard let port = NWEndpoint.Port(rawValue: request.port) else {
            return .unavailable("Invalid port \(request.port).")
        }
        guard !request.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unavailable("No target host configured.")
        }

        let parameters: NWParameters = request.isUDP ? .udp : .tcp
        if !request.allowsLoopback {
            parameters.prohibitedInterfaceTypes = [.loopback]
        }
        let box = ConnectivityConnectionBox(
            NWConnection(host: NWEndpoint.Host(request.host), port: port, using: parameters)
        )
        let gate = ConnectivityProbeGate()
        let timeout = max(0.2, request.timeoutSeconds)
        let payload = request.payload
        let isUDP = request.isUDP

        let outcome: ConnectivityProbeRawResult = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
            let finish: @Sendable (ConnectivityProbeRawResult) -> Void = { result in
                if gate.claim() {
                    box.cancel()
                    continuation.resume(returning: result)
                }
            }

            box.connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    switch payload {
                    case .none:
                        finish(ConnectivityProbeRawResult(state: .reached, detail: "Connected."))
                    case .data(let data):
                        box.connection.send(content: data, completion: .contentProcessed { error in
                            if let error {
                                finish(ConnectivityProbeRawResult(
                                    state: .unreachable,
                                    detail: "Send failed: \(error.localizedDescription)"
                                ))
                            } else {
                                finish(ConnectivityProbeRawResult(state: .reached, detail: "Payload delivered."))
                            }
                        })
                    case .readGreeting(let maxBytes):
                        if isUDP {
                            box.connection.receiveMessage { data, _, _, error in
                                if let error {
                                    finish(ConnectivityProbeRawResult(
                                        state: .unreachable,
                                        detail: "No datagram reply: \(error.localizedDescription)"
                                    ))
                                } else if let data, !data.isEmpty {
                                    finish(ConnectivityProbeRawResult(
                                        state: .reached,
                                        detail: ConnectivityProbeRunner.describe(datagram: data)
                                    ))
                                } else {
                                    finish(ConnectivityProbeRawResult(
                                        state: .unreachable,
                                        detail: "Empty datagram reply."
                                    ))
                                }
                            }
                        } else {
                            box.connection.receive(minimumIncompleteLength: 1, maximumLength: maxBytes) { data, _, _, error in
                                if let error {
                                    finish(ConnectivityProbeRawResult(
                                        state: .unreachable,
                                        detail: "No greeting: \(error.localizedDescription)"
                                    ))
                                } else if let data, !data.isEmpty {
                                    finish(ConnectivityProbeRawResult(
                                        state: .reached,
                                        detail: ConnectivityProbeRunner.describe(greeting: data)
                                    ))
                                } else {
                                    finish(ConnectivityProbeRawResult(
                                        state: .unreachable,
                                        detail: "Connection closed without data."
                                    ))
                                }
                            }
                        }
                    }
                case .failed(let error):
                    finish(ConnectivityProbeRawResult(state: .unreachable, detail: error.localizedDescription))
                case .cancelled:
                    finish(ConnectivityProbeRawResult(state: .cancelled, detail: "Probe cancelled."))
                case .waiting:
                    // Keep waiting until the timeout below decides the outcome.
                    break
                default:
                    break
                }
            }

            box.connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                finish(ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "No answer within \(ConnectivityProbeRunner.format(timeout))s.",
                    errorCode: "timeout"
                ))
            }
            }
        } onCancel: {
            box.cancel()
        }

        if Task.isCancelled, outcome.state != .reached {
            return ConnectivityProbeRawResult(state: .cancelled, detail: "Probe cancelled.")
        }
        return outcome
    }

    static func describe(greeting data: Data) -> String {
        let text = String(data: data.prefix(64), encoding: .utf8) ?? ""
        let cleaned = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Received \(data.count) byte(s)." : "Received: \(cleaned.prefix(60))"
    }

    static func describe(datagram data: Data) -> String {
        let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
        return "Datagram \(data.count) byte(s): \(hex)"
    }

    static func format(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds)
    }

    static func errnoMessage(_ code: Int32 = errno) -> String {
        String(cString: strerror(code)) + " (\(code))"
    }

    // MARK: Unix domain sockets

    /// Connects to a Unix domain socket path with a bounded, cancellable wait.
    /// Cleanup closes the descriptor and reports it; nothing is created on disk.
    public static func unixConnect(path: String, timeoutSeconds: TimeInterval) async -> ConnectivityProbeRawResult {
        let slice = pollSliceMilliseconds
        let result = await Task.detached(priority: .utility) { () -> ConnectivityProbeRawResult in
            var address = sockaddr_un()
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard bytes.count + 1 <= capacity else {
                return .unavailable("Socket path is longer than \(capacity - 1) bytes.")
            }
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { destination in
                    for (index, byte) in bytes.enumerated() {
                        destination[index] = CChar(bitPattern: byte)
                    }
                    destination[bytes.count] = 0
                }
            }

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "socket(AF_UNIX) failed: \(ConnectivityProbeRunner.errnoMessage())",
                    errorCode: "socket"
                )
            }
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

            let rc = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }

            var state = ConnectivityProbeState.reached
            var detail = "Connected."
            var code: String?

            if rc != 0 {
                if errno == EINPROGRESS || errno == EAGAIN {
                    let deadline = Date().addingTimeInterval(max(0.2, timeoutSeconds))
                    var connected = false
                    while Date() < deadline {
                        if Task.isCancelled {
                            Darwin.close(fd)
                            return ConnectivityProbeRawResult(
                                state: .cancelled,
                                detail: "Probe cancelled.",
                                cleanup: .completed("descriptor closed")
                            )
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let ready = Darwin.poll(&pfd, 1, slice)
                        if ready > 0 {
                            var soError: Int32 = 0
                            var length = socklen_t(MemoryLayout<Int32>.size)
                            Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
                            if soError == 0 {
                                connected = true
                            } else {
                                state = .unreachable
                                detail = "connect failed: \(ConnectivityProbeRunner.errnoMessage(soError))"
                                code = "connect"
                            }
                            break
                        } else if ready < 0 && errno != EINTR {
                            state = .unreachable
                            detail = "poll failed: \(ConnectivityProbeRunner.errnoMessage())"
                            code = "poll"
                            break
                        }
                    }
                    if !connected, state == .reached {
                        state = .unreachable
                        detail = "No answer within \(ConnectivityProbeRunner.format(timeoutSeconds))s."
                        code = "timeout"
                    }
                } else {
                    state = .unreachable
                    detail = "connect failed: \(ConnectivityProbeRunner.errnoMessage())"
                    code = "connect"
                }
            }

            Darwin.close(fd)
            return ConnectivityProbeRawResult(
                state: state,
                detail: detail,
                errorCode: code,
                cleanup: .completed("descriptor closed")
            )
        }.value

        if Task.isCancelled, result.state != .reached {
            return ConnectivityProbeRawResult(state: .cancelled, detail: "Probe cancelled.")
        }
        return result
    }

    private static func createShortSocketDirectory(
        maxSocketPathBytes: Int,
        socketFileName: String
    ) -> (directory: String?, errorCode: Int32?) {
        var candidates: [String] = []
        let size = Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            let written = Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size)
            if written > 0, written <= size {
                var userTemp = String(cString: buffer)
                while userTemp.count > 1, userTemp.hasSuffix("/") {
                    userTemp.removeLast()
                }
                if !userTemp.isEmpty, userTemp.hasPrefix("/") {
                    candidates.append(userTemp)
                }
            }
        }
        if !candidates.contains("/tmp") {
            candidates.append("/tmp")
        }

        var lastError: Int32?
        for root in candidates {
            let templatePath = (root as NSString).appendingPathComponent("os-XXXXXX")
            let predictedSocketPath = (templatePath as NSString).appendingPathComponent(socketFileName)
            guard predictedSocketPath.utf8.count <= maxSocketPathBytes else {
                continue
            }
            var template = Array(templatePath.utf8CString)
            var mkdtempError: Int32 = 0
            let created = template.withUnsafeMutableBufferPointer { buffer -> Bool in
                guard let base = buffer.baseAddress else { return false }
                if Darwin.mkdtemp(base) != nil {
                    return true
                }
                mkdtempError = errno
                return false
            }
            if created {
                let directory = String(cString: template)
                let finalSocketPath = (directory as NSString).appendingPathComponent(socketFileName)
                if finalSocketPath.utf8.count <= maxSocketPathBytes {
                    return (directory, nil)
                }
                _ = Darwin.rmdir(directory)
            } else if mkdtempError != 0 {
                lastError = mkdtempError
            }
        }
        return (nil, lastError)
    }

    /// Self-contained AF_UNIX round trip inside Osmium-owned temporary storage.
    /// The listener socket and its path are removed before the result is reported.
    public static func unixSelfTest(directory: URL, timeoutSeconds: TimeInterval = 2.0) async -> ConnectivityProbeRawResult {
        let requestedPath = directory.appendingPathComponent("os-\(UUID().uuidString.prefix(8)).sock", isDirectory: false).path
        let result = await Task.detached(priority: .utility) { () -> ConnectivityProbeRawResult in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "Scratch directory could not be created: \(error.localizedDescription)",
                    errorCode: "scratch"
                )
            }
            let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else {
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "socket(AF_UNIX) failed: \(ConnectivityProbeRunner.errnoMessage())",
                    errorCode: "socket"
                )
            }

            var path = requestedPath
            var address = sockaddr_un()
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            let maxSocketPathBytes = capacity - 1
            var temporarySocketDirectory: String?
            if bytes.count > maxSocketPathBytes {
                let shortSocketName = "s"
                let shortDirectoryResult = ConnectivityProbeRunner.createShortSocketDirectory(
                    maxSocketPathBytes: maxSocketPathBytes,
                    socketFileName: shortSocketName
                )
                guard let shortDirectory = shortDirectoryResult.directory else {
                    Darwin.close(listener)
                    if let errorCode = shortDirectoryResult.errorCode {
                        return ConnectivityProbeRawResult(
                            state: .unreachable,
                            detail: "Short socket directory could not be created: \(ConnectivityProbeRunner.errnoMessage(errorCode))",
                            errorCode: "scratch",
                            cleanup: .completed("listener closed")
                        )
                    }
                    return ConnectivityProbeRawResult(
                        state: .unavailable,
                        detail: "Socket path is longer than \(maxSocketPathBytes) bytes.",
                        cleanup: .completed("listener closed")
                    )
                }
                temporarySocketDirectory = shortDirectory
                path = (shortDirectory as NSString).appendingPathComponent(shortSocketName)
            }

            let socketPath = path
            let ownedTempDirectory = temporarySocketDirectory
            let cleanupResources: (_ socketBound: Bool) -> ConnectivityCleanupState = { socketBound in
                let pathRemoved = socketBound ? (Darwin.unlink(socketPath) == 0) : true
                let directoryRemoved = ownedTempDirectory.map { Darwin.rmdir($0) == 0 } ?? true
                if pathRemoved && directoryRemoved {
                    if socketBound {
                        return .completed("listener closed and socket path removed")
                    }
                    if ownedTempDirectory != nil {
                        return .completed("listener closed and temporary directory removed")
                    }
                    return .completed("listener closed")
                }
                if !pathRemoved {
                    return .failed("socket path could not be removed")
                }
                return .failed("temporary socket directory could not be removed")
            }

            let socketBytes = Array(socketPath.utf8)
            guard socketBytes.count <= maxSocketPathBytes else {
                Darwin.close(listener)
                return ConnectivityProbeRawResult(
                    state: .unavailable,
                    detail: "Socket path is longer than \(maxSocketPathBytes) bytes.",
                    cleanup: cleanupResources(false)
                )
            }
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: socketBytes.count + 1) { destination in
                    for (index, byte) in socketBytes.enumerated() { destination[index] = CChar(bitPattern: byte) }
                    destination[socketBytes.count] = 0
                }
            }

            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(listener, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else {
                let message = ConnectivityProbeRunner.errnoMessage()
                Darwin.close(listener)
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "bind failed: \(message)",
                    errorCode: "bind",
                    cleanup: cleanupResources(false)
                )
            }
            guard Darwin.listen(listener, 1) == 0 else {
                let message = ConnectivityProbeRunner.errnoMessage()
                Darwin.close(listener)
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "listen failed: \(message)",
                    errorCode: "listen",
                    cleanup: cleanupResources(true)
                )
            }

            let client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard client >= 0 else {
                let message = ConnectivityProbeRunner.errnoMessage()
                Darwin.close(listener)
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "client socket failed: \(message)",
                    errorCode: "socket",
                    cleanup: cleanupResources(true)
                )
            }

            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(client, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }

            var state = ConnectivityProbeState.reached
            var detail = "AF_UNIX round trip succeeded."
            var code: String?
            if connected != 0 {
                state = .unreachable
                detail = "connect failed: \(ConnectivityProbeRunner.errnoMessage())"
                code = "connect"
            } else {
                var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, Int32(max(0.2, timeoutSeconds) * 1000))
                if ready <= 0 {
                    state = .unreachable
                    detail = "No inbound connection within \(ConnectivityProbeRunner.format(timeoutSeconds))s."
                    code = "timeout"
                } else {
                    let accepted = Darwin.accept(listener, nil, nil)
                    if accepted < 0 {
                        state = .unreachable
                        detail = "accept failed: \(ConnectivityProbeRunner.errnoMessage())"
                        code = "accept"
                    } else {
                        Darwin.close(accepted)
                    }
                }
            }

            Darwin.close(client)
            Darwin.close(listener)
            return ConnectivityProbeRawResult(
                state: state,
                detail: detail,
                errorCode: code,
                cleanup: cleanupResources(true)
            )
        }.value

        if Task.isCancelled, result.state != .reached {
            return ConnectivityProbeRawResult(state: .cancelled, detail: "Probe cancelled.", cleanup: result.cleanup)
        }
        return result
    }

    // MARK: Protocol payloads

    public static func socks5Greeting() -> Data {
        Data([0x05, 0x01, 0x00])
    }

    public static func httpProbeRequest(host: String) -> Data {
        Data("GET / HTTP/1.0\r\nHost: \(host)\r\nConnection: close\r\n\r\n".utf8)
    }

    public static func natPMPExternalAddressRequest() -> Data {
        Data([0x00, 0x00])
    }

    public static func ssdpSearchRequest() -> Data {
        Data(
            ("M-SEARCH * HTTP/1.1\r\n" +
             "HOST: 239.255.255.250:1900\r\n" +
             "MAN: \"ssdp:discover\"\r\n" +
             "MX: 3\r\n" +
             "ST: ssdp:all\r\n\r\n").utf8
        )
    }
}
