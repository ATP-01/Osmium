// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WQ Files (WQWebSupport.h / WQWebServer.h) for Osmium.

import Foundation
import Security

public enum LANShareError: Error, Sendable, Equatable, LocalizedError {
    case noNetworkInterface
    case invalidRoot(String)
    case passwordTooShort(minimum: Int)
    case bindFailed(String)
    case alreadyRunning
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noNetworkInterface:
            return "No active Wi-Fi, wired, or Personal Hotspot IPv4 interface is available."
        case .invalidRoot(let path):
            return "Shared root is not an accessible directory: \(path)"
        case .passwordTooShort(let minimum):
            return "Fixed sharing password must be at least \(minimum) characters."
        case .bindFailed(let detail):
            return "Failed to bind LAN share socket: \(detail)"
        case .alreadyRunning:
            return "LAN share session is already running."
        case .ioFailed(let detail):
            return "LAN share I/O failed: \(detail)"
        }
    }
}

public enum LANShareStopReason: String, Codable, Sendable, Equatable {
    case userRequested
    case networkLost
    case appSuspended
    case serverError
    case deallocated
}

public enum LANShareState: Sendable, Equatable {
    case idle
    case running(address: URL, interfaceName: String)
    case stopped(LANShareStopReason)
    case failed(String)
}

public struct LANShareRootEntry: Sendable, Hashable, Codable {
    public let name: String
    public let path: String
    public let label: String?

    public init(name: String, path: String, label: String? = nil) {
        self.name = name
        self.path = path
        self.label = label
    }
}

public struct LANShareConfig: Sendable, Equatable {
    public let rootURL: URL
    public let title: String
    public let username: String
    public let fixedPassword: String?
    public let preferredPort: UInt16
    public let bindAddressOverride: String?
    public let allowUploads: Bool
    public let replaceExisting: Bool
    public let rootEntries: [LANShareRootEntry]

    public init(
        rootURL: URL,
        title: String,
        username: String = "osmium",
        fixedPassword: String? = nil,
        preferredPort: UInt16 = 8080,
        bindAddressOverride: String? = nil,
        allowUploads: Bool = false,
        replaceExisting: Bool = false,
        rootEntries: [LANShareRootEntry] = []
    ) {
        self.rootURL = rootURL
        self.title = title
        self.username = username
        self.fixedPassword = fixedPassword
        self.preferredPort = preferredPort
        self.bindAddressOverride = bindAddressOverride
        self.allowUploads = allowUploads
        self.replaceExisting = replaceExisting
        self.rootEntries = rootEntries
    }
}

public struct LANShareRequestLogEntry: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let method: String
    public let target: String
    public let statusCode: Int
    public let bytesTransferred: UInt64

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: String,
        target: String,
        statusCode: Int,
        bytesTransferred: UInt64 = 0
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.target = target
        self.statusCode = statusCode
        self.bytesTransferred = bytesTransferred
    }
}

public struct LANShareActivitySnapshot: Sendable, Equatable {
    public let activeConnections: Int
    public let activeUploads: Int
    public let bytesSent: UInt64
    public let bytesReceived: UInt64
    public let allowUploads: Bool
    public let replaceExisting: Bool

    public init(
        activeConnections: Int,
        activeUploads: Int,
        bytesSent: UInt64,
        bytesReceived: UInt64,
        allowUploads: Bool,
        replaceExisting: Bool
    ) {
        self.activeConnections = activeConnections
        self.activeUploads = activeUploads
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.allowUploads = allowUploads
        self.replaceExisting = replaceExisting
    }
}

public enum LANShareByteRangeResult: Sendable, Equatable {
    case none
    case partial(start: UInt64, last: UInt64)
    case unsatisfiable
}

/// Foundation-only validation, path, range, auth-backoff, and naming helpers
/// ported from WQ Files (`WQWebSupport.h`).
public enum LANShareSupport {
    public static let stagePrefix = ".osmium-upload-"
    public static let legacyStagePrefix = ".wq-upload-"
    public static let minimumFixedPasswordLength = 6
    public static let randomPasswordLength = 8
    public static let authFreeFailuresPerPeer = 8
    public static let authFreeFailuresGlobal = 64
    public static let uploadFreeSpaceReserveBytes: UInt64 = 256 * 1024 * 1024

    public static func isStageName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix(stagePrefix) || lower.hasPrefix(legacyStagePrefix)
    }

    /// Exponential lockout after `authFreeFailuresPerPeer` consecutive wrong passwords:
    /// 15s, 30s, 60s, 120s, 240s, 480s, capped at 600s.
    public static func authLockout(failures: Int) -> TimeInterval {
        guard failures >= authFreeFailuresPerPeer else { return 0 }
        let steps = failures - authFreeFailuresPerPeer
        if steps >= 6 { return 600 }
        return 15.0 * Double(1 << steps)
    }

    /// Global lockout across all peers after `authFreeFailuresGlobal` wrong passwords.
    public static func authLockoutGlobal(failures: Int) -> TimeInterval {
        guard failures >= authFreeFailuresGlobal else { return 0 }
        return authLockout(failures: failures - authFreeFailuresGlobal + authFreeFailuresPerPeer)
    }

    /// `base` + `suffix` (+ "." + `ext`) within the 255-byte UTF-8 filename limit,
    /// trimming whole composed character sequences off the end of `base` when needed.
    public static func uploadCandidateName(base: String, ext: String, suffix: String) -> String {
        let tail = ext.isEmpty ? suffix : "\(suffix).\(ext)"
        var head = base
        while !head.isEmpty, (head + tail).utf8.count > 255 {
            head.removeLast()
        }
        return head + tail
    }

    /// Decode a URL path suffix into validated relative path components.
    /// Rejects `.`, `..`, embedded `/` or `\`, NUL bytes, and staging prefixes.
    public static func parsePathComponents(_ encoded: String) -> [String]? {
        var components: [String] = []
        for raw in encoded.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = String(raw).removingPercentEncoding, !decoded.isEmpty else {
                return nil
            }
            if isStageName(decoded)
                || decoded == "."
                || decoded == ".."
                || decoded.contains("/")
                || decoded.contains("\\")
                || decoded.contains("\0")
            {
                return nil
            }
            components.append(decoded)
        }
        return components
    }

    public static func encodePathComponent(_ component: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    public static func encodePath(_ components: [String]) -> String {
        components.map(encodePathComponent).joined(separator: "/")
    }

    public static func htmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        for ch in text {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    /// Strict ASCII decimal unsigned integer parser, max 19 digits.
    /// Rejects empty strings, signs, spaces, and non-digit suffixes.
    public static func parseStrictUnsigned(_ text: String?) -> UInt64? {
        guard let text, !text.isEmpty, text.count <= 19 else { return nil }
        var value: UInt64 = 0
        for scalar in text.unicodeScalars {
            guard scalar.value >= 0x30 && scalar.value <= 0x39 else { return nil }
            value = value * 10 + UInt64(scalar.value - 0x30)
        }
        return value
    }

    /// Whether an upload of `length` bytes fits alongside `available` free bytes:
    /// requires space for the temp copy + staged destination copy plus 256 MB reserve.
    public static func uploadFits(length: UInt64, available: UInt64) -> Bool {
        available > uploadFreeSpaceReserveBytes && length <= (available - uploadFreeSpaceReserveBytes) / 2
    }

    /// Parse a single HTTP `Range` header for a file of `fileSize` bytes:
    /// `bytes=a-b`, `bytes=a-`, or `bytes=-n`.
    /// Multi-range headers and malformed syntax return `.none` (serve full file).
    /// Well-formed ranges outside the file or `-0` return `.unsatisfiable` (416).
    public static func parseRange(header: String, fileSize: UInt64) -> LANShareByteRangeResult {
        guard fileSize > 0, header.hasPrefix("bytes="), !header.contains(",") else {
            return .none
        }
        let spec = String(header.dropFirst(6))
        let parts = spec.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .none }
        let startPart = String(parts[0])
        let endPart = String(parts[1])

        var first: UInt64 = 0
        var last: UInt64 = fileSize - 1

        if !startPart.isEmpty {
            guard let parsedFirst = parseStrictUnsigned(startPart) else { return .none }
            first = parsedFirst
            if !endPart.isEmpty {
                guard let parsedEnd = parseStrictUnsigned(endPart) else { return .none }
                if parsedEnd < first { return .none }
                last = min(parsedEnd, fileSize - 1)
            }
            if first >= fileSize { return .unsatisfiable }
        } else {
            guard let suffixLength = parseStrictUnsigned(endPart) else { return .none }
            if suffixLength == 0 { return .unsatisfiable }
            first = suffixLength >= fileSize ? 0 : fileSize - suffixLength
        }
        return .partial(start: first, last: last)
    }

    /// Constant-time comparison even when lengths differ, avoiding length oracle leaks.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard !rhs.isEmpty else { return false }
        let a = [UInt8](lhs)
        let b = [UInt8](rhs)
        var diff: UInt8 = (a.count == b.count) ? 0 : 1
        for i in 0..<b.count {
            let lhsByte: UInt8 = i < a.count ? a[i] : 0
            diff |= lhsByte ^ b[i]
        }
        return diff == 0
    }

    public static func generateRandomPassword(length: Int = randomPasswordLength) -> String {
        // Excludes ambiguous glyphs: 0/O, 1/l/I.
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        let count = max(1, length)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...UInt8.max)
            }
        }
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    public static func validateFixedPassword(_ password: String) throws {
        guard password.count >= minimumFixedPasswordLength else {
            throw LANShareError.passwordTooShort(minimum: minimumFixedPasswordLength)
        }
    }
}
