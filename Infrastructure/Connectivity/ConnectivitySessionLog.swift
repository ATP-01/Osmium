// SPDX-License-Identifier: GPL-3.0-only
// Rolling session log and capped anomaly report for the E3 diagnostics surface.
// Every stored message is redacted first, so pairing codes, tokens, identity
// identifiers and full private paths never reach the log, the clipboard or a share sheet.

import Foundation

public actor ConnectivitySessionLog {
    public static let maxLines = 1_200
    public static let maxBytes = 512 * 1024

    private let fileURL: URL
    private let anomalyURL: URL
    private let anomalySeenURL: URL

    private var entries: [ConnectivityLogEntry] = []
    private var nextSequence = 1
    private var loaded = false
    private var anomalies: [ConnectivityAnomalyRecord] = []
    private var anomaliesLoaded = false
    private var anomalyReportSeen = true

    public init(directory: URL) {
        let base = directory.standardizedFileURL
        self.fileURL = base.appendingPathComponent("session-log.json", isDirectory: false)
        self.anomalyURL = base.appendingPathComponent("anomaly-report.json", isDirectory: false)
        self.anomalySeenURL = base.appendingPathComponent("anomaly-seen.json", isDirectory: false)
    }

    // MARK: - Log

    public func append(
        _ message: String,
        category: String = "session",
        level: ConnectivityLogLevel = .info
    ) {
        loadIfNeeded()
        let entry = ConnectivityLogEntry(
            sequence: nextSequence,
            timestamp: Date(),
            category: ConnectivityLogRedactor.redact(category),
            level: level,
            message: ConnectivityLogRedactor.redact(message)
        )
        nextSequence += 1
        entries.append(entry)
        trim()
        persist()
    }

    public func allEntries() -> [ConnectivityLogEntry] {
        loadIfNeeded()
        return entries
    }

    public func entryCount() -> Int {
        loadIfNeeded()
        return entries.count
    }

    /// Plain-text export of the whole log or of one sequence range.
    public func plainText(sequenceRange: ClosedRange<Int>? = nil) -> String {
        loadIfNeeded()
        let selected = sequenceRange.map { range in
            entries.filter { range.contains($0.sequence) }
        } ?? entries
        let formatter = ISO8601DateFormatter()
        return selected
            .map { "\(formatter.string(from: $0.timestamp)) [\(level($0.level))] \($0.category): \($0.message)" }
            .joined(separator: "\n")
    }

    /// Clears the log and verifies by reread that the cleared state is
    /// what persisted; a silent write failure must not report success.
    public func clear() throws {
        loadIfNeeded()
        entries.removeAll()
        try persistThrowing()
        let data = try Data(contentsOf: fileURL)
        let decoded = try AtomicFileIO.makeDecoder().decode(
            [ConnectivityLogEntry].self, from: data
        )
        guard decoded.isEmpty else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func level(_ value: ConnectivityLogLevel) -> String {
        switch value {
        case .info: return "info"
        case .warning: return "warn"
        case .failure: return "fail"
        }
    }

    private func trim() {
        if entries.count > Self.maxLines {
            entries.removeFirst(entries.count - Self.maxLines)
        }
        var encodedBytes = encodedSize()
        while encodedBytes > Self.maxBytes, entries.count > 1 {
            let dropCount = max(1, entries.count / 8)
            entries.removeFirst(min(dropCount, entries.count - 1))
            encodedBytes = encodedSize()
        }
    }

    private func encodedSize() -> Int {
        (try? AtomicFileIO.makeEncoder().encode(entries).count) ?? 0
    }

    private func persist() {
        // Appending is best-effort logging; explicit clear/mark-seen
        // actions use the throwing paths below.
        try? persistThrowing()
    }

    private func persistThrowing() throws {
        let data = try AtomicFileIO.makeEncoder().encode(entries)
        try AtomicFileIO.writeAtomically(data, to: fileURL)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? AtomicFileIO.makeDecoder().decode([ConnectivityLogEntry].self, from: data)
        else {
            return
        }
        entries = decoded
        nextSequence = (decoded.map(\.sequence).max() ?? 0) + 1
        trim()
    }

    // MARK: - Anomaly report

    public func recordAnomaly(_ kind: ConnectivityAnomalyKind, detail: String) {
        loadAnomaliesIfNeeded()
        anomalies.append(
            ConnectivityAnomalyRecord(
                kind: kind,
                detail: ConnectivityLogRedactor.redact(detail)
            )
        )
        anomalyReportSeen = false
        try? FileManager.default.removeItem(at: anomalySeenURL)
        persistAnomalies()
    }

    public func anomalyReport() -> ConnectivityAnomalyReport? {
        loadAnomaliesIfNeeded()
        guard !anomalies.isEmpty else { return nil }
        return ConnectivityAnomalyReport(records: anomalies)
    }

    public func hasUnseenAnomalyReport() -> Bool {
        loadAnomaliesIfNeeded()
        return !anomalyReportSeen && !anomalies.isEmpty
    }

    /// Marks the anomaly report seen and persists that flag (it was
    /// previously memory-only, so every relaunch resurfaced the report).
    /// Persistence failure throws and restores the unseen state.
    public func markAnomalyReportSeen() throws {
        loadAnomaliesIfNeeded()
        anomalyReportSeen = true
        do {
            let data = try AtomicFileIO.makeEncoder().encode(true)
            try AtomicFileIO.writeAtomically(data, to: anomalySeenURL)
            let reread = try Data(contentsOf: anomalySeenURL)
            guard try AtomicFileIO.makeDecoder().decode(Bool.self, from: reread) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            anomalyReportSeen = false
            throw error
        }
    }

    public func clearAnomalyReport() {
        loadAnomaliesIfNeeded()
        anomalies.removeAll()
        anomalyReportSeen = true
        try? FileManager.default.removeItem(at: anomalySeenURL)
        persistAnomalies()
    }

    private func persistAnomalies() {
        let payload = ConnectivityAnomalyReport(records: anomalies)
        guard let data = try? AtomicFileIO.makeEncoder().encode(payload) else { return }
        guard data.count <= ConnectivityAnomalyReport.maxBytes else {
            // Drop the oldest records until the report fits the 256 KB cap.
            var trimmed = anomalies
            while trimmed.count > 1 {
                trimmed.removeFirst()
                let candidate = ConnectivityAnomalyReport(records: trimmed)
                guard let candidateData = try? AtomicFileIO.makeEncoder().encode(candidate) else { break }
                if candidateData.count <= ConnectivityAnomalyReport.maxBytes {
                    anomalies = trimmed
                    try? AtomicFileIO.writeAtomically(candidateData, to: anomalyURL)
                    return
                }
            }
            anomalies = []
            try? FileManager.default.removeItem(at: anomalyURL)
            return
        }
        try? AtomicFileIO.writeAtomically(data, to: anomalyURL)
    }

    private func loadAnomaliesIfNeeded() {
        guard !anomaliesLoaded else { return }
        anomaliesLoaded = true
        guard let data = try? Data(contentsOf: anomalyURL),
              data.count <= ConnectivityAnomalyReport.maxBytes,
              let decoded = try? AtomicFileIO.makeDecoder().decode(ConnectivityAnomalyReport.self, from: data)
        else {
            return
        }
        anomalies = decoded.records
        if let seenData = try? Data(contentsOf: anomalySeenURL),
           let seen = try? AtomicFileIO.makeDecoder().decode(Bool.self, from: seenData) {
            anomalyReportSeen = seen
        } else {
            anomalyReportSeen = false
        }
    }
}
