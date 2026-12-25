// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (NotificationSoundLogParser.swift) for Osmium.

import Foundation

/// Bounded in-memory parser for `com.apple.syslog_relay` output that joins
/// notification requests to concrete sound files played by each app.
/// Never fabricates a filename for a system default tone and retains no raw log lines.
public final class NotificationSoundLogParser {
    private struct Timed<T> {
        var value: T
        var time: Date
    }

    private struct PendingSound {
        var filename: String?
        var origin: CapturedNotificationSound.Origin = .unknown
        var relativeLocation: String?
        var isSystemDefault = false
        var firstSeen: Date
        var hasConcreteFile: Bool { filename != nil || isSystemDefault }
    }

    private let now: @Sendable () -> Date
    private let options: NotificationLogParserOptions

    private var bundleByRequest: [String: Timed<String>] = [:]
    private var pendingByRequest: [String: Timed<PendingSound>] = [:]
    private var lineBuffer = ""

    private var activeRequest: String?
    private var activeUntil: Date = .distantPast

    public private(set) var results: [String: CapturedNotificationSound] = [:]

    public init(
        now: @escaping @Sendable () -> Date = Date.init,
        options: NotificationLogParserOptions = NotificationLogParserOptions()
    ) {
        self.now = now
        self.options = options
    }

    public func reset() {
        bundleByRequest.removeAll()
        pendingByRequest.removeAll()
        lineBuffer = ""
        activeRequest = nil
        activeUntil = .distantPast
        results.removeAll()
    }

    public var capturedSounds: [CapturedNotificationSound] {
        results.values.sorted { $0.lastSeen > $1.lastSeen }
    }

    @discardableResult
    public func consume(_ chunk: String) -> [CapturedNotificationSound] {
        lineBuffer += chunk
        var emitted: [CapturedNotificationSound] = []
        while let idx = lineBuffer.firstIndex(where: { $0 == "\n" || $0 == "\u{0}" }) {
            let raw = String(lineBuffer[lineBuffer.startIndex..<idx])
            lineBuffer.removeSubrange(lineBuffer.startIndex...idx)
            emitted.append(contentsOf: process(line: raw))
        }
        if lineBuffer.utf8.count > options.maxLineLength {
            lineBuffer = ""
        }
        return emitted
    }

    @discardableResult
    public func consumeLine(_ line: String) -> [CapturedNotificationSound] {
        process(line: line)
    }

    @discardableResult
    public func finish() -> [CapturedNotificationSound] {
        guard !lineBuffer.isEmpty else { return [] }
        let trailing = lineBuffer
        lineBuffer = ""
        return process(line: trailing)
    }

    private func process(line rawLine: String) -> [CapturedNotificationSound] {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.utf8.count > options.maxLineLength { return [] }
        let t = now()
        expire(reference: t)
        var emitted: [CapturedNotificationSound] = []

        if line.contains("create"), line.contains("id="), line.contains("bundle=") {
            if let id = Self.firstGroup(Self.createID, in: line),
               let bundle = Self.firstGroup(Self.createBundle, in: line),
               Self.isValidBundleID(bundle)
            {
                associate(request: id, bundle: bundle, at: t, into: &emitted)
                return emitted
            }
        }

        if let match = Self.firstTwoGroups(Self.bracketApp, in: line),
           Self.isValidBundleID(match.0)
        {
            associate(request: match.1, bundle: match.0, at: t, into: &emitted)
            return emitted
        }

        if let id = Self.firstGroup(Self.playSound, in: line) {
            activeRequest = id
            activeUntil = t.addingTimeInterval(options.continuationWindow)
            applySoundFields(from: line, to: id, at: t, into: &emitted)
            return emitted
        }

        if let id = activeRequest, t <= activeUntil, Self.hasSoundField(line) {
            applySoundFields(from: line, to: id, at: t, into: &emitted)
            return emitted
        }

        if !line.trimmingCharacters(in: .whitespaces).isEmpty, !Self.hasSoundField(line) {
            activeRequest = nil
        }
        return emitted
    }

    private func applySoundFields(
        from line: String,
        to request: String,
        at t: Date,
        into emitted: inout [CapturedNotificationSound]
    ) {
        var pending = pendingByRequest[request]?.value ?? PendingSound(firstSeen: t)

        if let url = Self.firstGroup(Self.externalURL, in: line) ?? Self.firstGroup(Self.soundURL, in: line),
           let path = Self.fileURLPath(url)
        {
            let info = Self.analyze(path: path)
            pending.filename = info.filename
            pending.origin = info.origin
            pending.relativeLocation = info.relative
            pending.isSystemDefault = false
        } else if let tone = Self.firstGroup(Self.toneIdentifier, in: line) {
            if let ext = Self.externalTonePath(tone) {
                let info = Self.analyze(path: ext)
                if pending.filename == nil {
                    pending.filename = info.filename
                    pending.origin = info.origin
                    pending.relativeLocation = info.relative
                }
            } else if Self.isSystemTone(tone) {
                if pending.filename == nil {
                    pending.isSystemDefault = true
                }
            }
        }

        pendingByRequest[request] = Timed(value: pending, time: t)
        trim(&pendingByRequest)
        finalizeIfReady(request: request, at: t, into: &emitted)
    }

    private func associate(
        request: String,
        bundle: String,
        at t: Date,
        into emitted: inout [CapturedNotificationSound]
    ) {
        bundleByRequest[request] = Timed(value: bundle, time: t)
        trim(&bundleByRequest)
        finalizeIfReady(request: request, at: t, into: &emitted)
    }

    private func finalizeIfReady(
        request: String,
        at t: Date,
        into emitted: inout [CapturedNotificationSound]
    ) {
        guard let bundleEntry = bundleByRequest[request],
              let pendingEntry = pendingByRequest[request],
              pendingEntry.value.hasConcreteFile
        else {
            return
        }
        guard abs(bundleEntry.time.timeIntervalSince(pendingEntry.value.firstSeen)) <= options.requestTTL else {
            return
        }

        let pending = pendingEntry.value
        let sound = CapturedNotificationSound(
            bundleID: bundleEntry.value,
            filename: (pending.filename ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            origin: pending.isSystemDefault ? .system : pending.origin,
            relativeLocation: pending.relativeLocation,
            lastSeen: t
        )

        if var existing = results[sound.id] {
            if t > existing.lastSeen { existing.lastSeen = t }
            if existing.origin == .unknown, sound.origin != .unknown {
                existing.origin = sound.origin
                existing.relativeLocation = sound.relativeLocation ?? existing.relativeLocation
            }
            results[sound.id] = existing
        } else {
            results[sound.id] = sound
        }
        if let saved = results[sound.id] {
            emitted.append(saved)
        }
        pendingByRequest[request] = nil
    }

    private func expire(reference t: Date) {
        let ttl = options.requestTTL
        bundleByRequest = bundleByRequest.filter { t.timeIntervalSince($0.value.time) <= ttl }
        pendingByRequest = pendingByRequest.filter { t.timeIntervalSince($0.value.time) <= ttl }
    }

    private func trim<V>(_ map: inout [String: Timed<V>]) {
        guard map.count > options.capacity else { return }
        let overflow = map.count - options.capacity
        let oldest = map.sorted { $0.value.time < $1.value.time }.prefix(overflow).map(\.key)
        for key in oldest {
            map[key] = nil
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let createID = regex(#"\bid\s*=\s*([A-Za-z0-9][A-Za-z0-9\-]{2,})"#)
    private static let createBundle = regex(#"\bbundle\s*=\s*([A-Za-z0-9][A-Za-z0-9._\-]+)"#)
    private static let bracketApp = regex(#"^\s*\[([A-Za-z0-9][A-Za-z0-9._\-]+)\]\s+(?:Adding notification request|Saving notification)\s+([A-Za-z0-9][A-Za-z0-9\-]{2,})"#)
    private static let playSound = regex(#"Play sound for notification\s+([A-Za-z0-9][A-Za-z0-9\-]{2,})\s*:"#)
    private static let toneIdentifier = regex(#"toneIdentifier\s*=\s*"?([^"\s,>]+)"?"#)
    private static let externalURL = regex(#"externalToneFileURL\s*=\s*(file:[^\s,>}]+)"#)
    private static let soundURL = regex(#"soundFileURL\s*=\s*(file:[^\s,>}]+)"#)
    private static let trailingUUID = regex(#"-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#)

    private static func hasSoundField(_ line: String) -> Bool {
        line.contains("toneIdentifier") || line.contains("externalToneFileURL") || line.contains("soundFileURL")
    }

    public static func isValidBundleID(_ s: String) -> Bool {
        let pattern = #"^[A-Za-z0-9][A-Za-z0-9\-]*(\.[A-Za-z0-9][A-Za-z0-9\-]*)+$"#
        guard s.range(of: pattern, options: .regularExpression) != nil else { return false }
        return s.contains(where: { $0.isLetter })
    }

    private static func isSystemTone(_ tone: String) -> Bool {
        let lower = tone.lowercased()
        return lower == "default" || lower.hasPrefix("system:") || lower == "none" || lower.hasPrefix("ctcall")
    }

    public static func externalTonePath(_ tone: String) -> String? {
        guard tone.lowercased().hasPrefix("externaltone:") else { return nil }
        let path = String(tone.dropFirst("externalTone:".count))
        return path.isEmpty ? nil : path
    }

    public static func fileURLPath(_ raw: String) -> String? {
        if let url = URL(string: raw), url.isFileURL { return url.path }
        guard let range = raw.range(of: "file://") else { return nil }
        let rest = String(raw[range.upperBound...])
        let path = rest.hasPrefix("/") ? rest : "/" + rest
        return path.removingPercentEncoding ?? path
    }

    public struct PathInfo: Sendable, Equatable {
        public let filename: String
        public let origin: CapturedNotificationSound.Origin
        public let relative: String?
    }

    public static func analyze(path: String) -> PathInfo {
        var last = CapturedNotificationSound.cleanedName((path as NSString).lastPathComponent)
        if let match = trailingUUID.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)),
           let range = Range(match.range, in: last)
        {
            let stripped = String(last[..<range.lowerBound])
            if stripped.contains(".") { last = stripped }
        }

        let origin: CapturedNotificationSound.Origin
        if path.contains("/Containers/Shared/AppGroup/") || path.contains("/Shared/SystemGroup/") {
            origin = .appGroup
        } else if path.contains("/Containers/Data/Application/") || path.contains("/Data/Application/") {
            origin = .appData
        } else if path.contains("/Bundle/Application/") || path.contains(".app/") {
            origin = .bundle
        } else {
            origin = .unknown
        }
        return PathInfo(filename: last, origin: origin, relative: relativeLocation(path: path, origin: origin))
    }

    private static func relativeLocation(path: String, origin: CapturedNotificationSound.Origin) -> String? {
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count >= 2 else { return nil }
        let dir = Array(comps.dropLast())
        switch origin {
        case .appData, .appGroup:
            if let index = dir.firstIndex(of: "Library") {
                return dir[index...].joined(separator: "/")
            }
            return dir.suffix(2).joined(separator: "/")
        case .bundle:
            if let index = dir.firstIndex(where: { $0.hasSuffix(".app") }) {
                return dir[index...].joined(separator: "/")
            }
            return dir.suffix(1).joined(separator: "/")
        case .unknown, .system:
            return dir.suffix(2).joined(separator: "/")
        }
    }

    private static func firstGroup(_ re: NSRegularExpression, in s: String) -> String? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s)
        else {
            return nil
        }
        return String(s[r])
    }

    private static func firstTwoGroups(_ re: NSRegularExpression, in s: String) -> (String, String)? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range),
              m.numberOfRanges > 2,
              let r1 = Range(m.range(at: 1), in: s),
              let r2 = Range(m.range(at: 2), in: s)
        else {
            return nil
        }
        return (String(s[r1]), String(s[r2]))
    }
}
