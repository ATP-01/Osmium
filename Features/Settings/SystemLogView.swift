import Darwin
import SwiftUI
import UIKit

/// The bridge diagnostics log in Documents. The native bridge and
/// Swift both append one line per O_APPEND write, so concurrent
/// writers never clobber each other or a fresh session header.
enum SystemLogFile {
    static let fileName = "osmium-system-access.log"

    static func url(documentsRootURL: URL) -> URL {
        documentsRootURL.appendingPathComponent(fileName)
    }

    static var defaultDocumentsURL: URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first
    }

    /// Appends one session header per process launch so a cumulative
    /// log can be segmented by install/session (the 2026-12-26 device
    /// log spanned several versions with no markers at all).
    /// Append-only; never truncates.
    static func appendSessionHeaderOnce() {
        headerLock.lock()
        defer { headerLock.unlock() }
        guard !headerWritten, let documents = defaultDocumentsURL
        else { return }
        // Only latch on success: a failed first attempt (Documents
        // not ready, transient IO) retries on the next call instead
        // of silently losing the session marker.
        headerWritten = appendSessionHeader(
            to: url(documentsRootURL: documents))
    }

    private static let headerLock = NSLock()
    // Guarded by headerLock on every access.
    private nonisolated(unsafe) static var headerWritten = false

    @discardableResult
    static func appendSessionHeader(to url: URL) -> Bool {
        let version =
            Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build =
            Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var header =
            "[osmium] ===== session start \(formatter.string(from: Date()))"
            + " · Osmium \(version) (\(build))"
            + " · \(ProcessInfo.processInfo.operatingSystemVersionString) =====\n"
        // A crashed previous session may have left a partial line;
        // the header must start its own line to segment the log.
        if let handle = try? FileHandle(forReadingFrom: url) {
            let size = (try? handle.seekToEnd()) ?? 0
            if size > 0 {
                try? handle.seek(toOffset: size - 1)
                if let last = try? handle.read(upToCount: 1),
                    last.first != 0x0A {
                    header = "\n" + header
                }
            }
            try? handle.close()
        }
        return append(Data(header.utf8), to: url)
    }

    /// O_APPEND single open: no seek-to-end race with a concurrent
    /// bridge write and no create-vs-truncate TOCTOU window.
    @discardableResult
    static func append(_ data: Data, to url: URL) -> Bool {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return data.isEmpty }
            var written = 0
            while written < data.count {
                let result = write(fd, base + written, data.count - written)
                if result < 0 && errno == EINTR { continue }
                if result <= 0 { return false }
                written += result
            }
            return true
        }
    }

    /// Removes the file and starts a fresh session segment. Remove
    /// (not truncate): a bridge write that already seeked to the old
    /// EOF lands in the unlinked inode instead of leaving a sparse
    /// NUL hole at the old offset; the next bridge write recreates
    /// the file through its own fallback.
    /// False when the old log could not be removed or the fresh
    /// header could not be written: clear must never fake success.
    @discardableResult
    static func clear(at url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return false
            }
        }
        return appendSessionHeader(to: url)
    }

    struct TailScan: Sendable {
        var exists: Bool
        var text: String
        var totalLines: Int
        var renderedLines: Int
        var byteTruncated: Bool
    }

    /// Chunked scan: count every line but retain only the tail.
    /// The log is append-only and unbounded (the 0.3.0 probe storm
    /// grew it past 5000 lines), so reading it whole to show the
    /// last lines multiplies memory for nothing. Honours task
    /// cancellation between chunks; a cancelled scan returns
    /// exists=false and the caller discards it by generation.
    static func tailScan(
        url: URL, lineCap: Int, byteCap: Int = 8_388_608
    ) -> TailScan {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return TailScan(exists: false, text: "", totalLines: 0,
                            renderedLines: 0, byteTruncated: false)
        }
        defer { try? handle.close() }
        var newlineCount = 0
        var tailNewlines = 0
        var tail = Data()
        var lastByte: UInt8?
        var byteTruncated = false
        while let chunk = try? handle.read(upToCount: 262_144),
            !chunk.isEmpty {
            if Task.isCancelled {
                return TailScan(exists: false, text: "", totalLines: 0,
                                renderedLines: 0, byteTruncated: false)
            }
            let chunkNewlines = chunk.filter { $0 == 0x0A }.count
            newlineCount += chunkNewlines
            tailNewlines += chunkNewlines
            lastByte = chunk.last
            tail.append(chunk)
            if tailNewlines > lineCap + 512 {
                var toDrop = tailNewlines - lineCap
                var index = tail.startIndex
                while toDrop > 0 && index < tail.endIndex {
                    if tail[index] == 0x0A { toDrop -= 1 }
                    index += 1
                }
                tail.removeSubrange(tail.startIndex..<index)
                tailNewlines = lineCap
            }
            // Byte cap too: a few enormous lines must not hang
            // Text layout even under the line cap.
            if tail.count > byteCap {
                byteTruncated = true
                var slice = Data(tail.suffix(byteCap))
                // Drop the partial first line (and any split
                // UTF-8 scalar with it), then recount: the
                // line prune above must not run on stale counts.
                if let newline = slice.firstIndex(of: 0x0A) {
                    slice.removeSubrange(slice.startIndex...newline)
                }
                tail = slice
                tailNewlines = tail.filter { $0 == 0x0A }.count
            }
        }
        let total = newlineCount
            + (lastByte != nil && lastByte != 0x0A ? 1 : 0)
        var lines = String(decoding: tail, as: UTF8.self).split(
            separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let rendered = lines.suffix(lineCap)
        return TailScan(
            exists: true, text: rendered.joined(separator: "\n"),
            totalLines: total, renderedLines: rendered.count,
            byteTruncated: byteTruncated)
    }
}

/// Full-screen log viewer (Settings → Log): monospaced, selectable,
/// tail-capped rendering; copy/share always carry the full file.
struct SystemLogView: View {
    let documentsRootURL: URL

    @State private var renderedText = ""
    @State private var totalLines = 0
    @State private var renderedLines = 0
    @State private var byteTruncated = false
    @State private var alertFailure: String?
    @State private var isLoading = true
    @State private var fileExists = false
    @State private var confirmClear = false
    @State private var copied = false
    @State private var reloadGeneration = 0
    @State private var reloadTask: Task<Void, Never>?

    private static let renderedLineCap = 3000

    private var logURL: URL {
        SystemLogFile.url(documentsRootURL: documentsRootURL)
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !fileExists || renderedText.isEmpty {
                ContentUnavailableView(
                    "settings.log.empty.title",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("settings.log.empty.message")
                )
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if renderedLines < totalLines || byteTruncated {
                            Text(
                                String(
                                    format: NSLocalizedString(
                                        "settings.log.truncated_format",
                                        comment: ""),
                                    renderedLines, totalLines)
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Text(renderedText)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear
                            .frame(height: 1)
                            .id("settings.log.bottom")
                    }
                    .padding(12)
                }
                .accessibilityIdentifier("settings.log.text")
                .onAppear {
                    proxy.scrollTo("settings.log.bottom", anchor: .bottom)
                }
                .onChange(of: totalLines) { _, _ in
                    proxy.scrollTo("settings.log.bottom", anchor: .bottom)
                }
                }
            }
        }
        .navigationTitle("settings.log.title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        copyFullLog()
                    } label: {
                        Label(
                            LocalizedStringKey(
                                copied
                                    ? "settings.log.copied"
                                    : "settings.log.copy"),
                            systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(!fileExists)
                    .accessibilityIdentifier("settings.log.copy")

                    if fileExists {
                        ShareLink(item: logURL) {
                            Label(
                                "settings.log.share",
                                systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("settings.log.share")
                    }

                    Button {
                        startReload()
                    } label: {
                        Label(
                            "settings.log.refresh",
                            systemImage: "arrow.clockwise")
                    }
                    .accessibilityIdentifier("settings.log.refresh")

                    Divider()

                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Label("settings.log.clear", systemImage: "trash")
                    }
                    .disabled(!fileExists)
                    .accessibilityIdentifier("settings.log.clear")
                } label: {
                    // Copied feedback must be visible outside the
                    // menu, which dismisses on tap.
                    Image(systemName: copied
                        ? "checkmark.circle.fill" : "ellipsis.circle")
                }
                .accessibilityIdentifier("settings.log.menu")
                .accessibilityLabel(Text("settings.log.title"))
            }
        }
        .confirmationDialog(
            "settings.log.clear.confirm.title",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("settings.log.clear", role: .destructive) {
                clearLog()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.log.clear.confirm.message")
        }
        .failureAlert(message: $alertFailure)
        .task { await reload() }
    }

    private func startReload() {
        // Cancel the prior scan: repeated refresh taps must not
        // stack concurrent full-file scans.
        reloadTask?.cancel()
        reloadTask = Task { await reload() }
    }

    private func reload() async {
        // Spinner only on first load; refresh keeps the current
        // content (and scroll position) on screen.
        if renderedText.isEmpty { isLoading = true }
        reloadGeneration += 1
        let generation = reloadGeneration
        let url = logURL
        let cap = Self.renderedLineCap
        let scan = Task.detached(priority: .userInitiated) {
            SystemLogFile.tailScan(url: url, lineCap: cap)
        }
        let result = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
        guard generation == reloadGeneration, !Task.isCancelled
        else { return }
        fileExists = result.exists
        renderedText = result.text
        totalLines = result.totalLines
        renderedLines = result.renderedLines
        byteTruncated = result.byteTruncated
        isLoading = false
    }

    private func copyFullLog() {
        let url = logURL
        Task { @MainActor in
            // The log is unbounded; copying hundreds of MB into the
            // pasteboard risks jetsam. Share the file instead.
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> Result<String, CopyFailure> in
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path)
                let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
                guard size <= 33_554_432 else { return .failure(.tooLarge) }
                guard let data = try? Data(contentsOf: url) else {
                    return .failure(.unreadable)
                }
                return .success(String(decoding: data, as: UTF8.self))
            }.value
            switch outcome {
            case .success(let text):
                UIPasteboard.general.string = text
                copied = true
                try? await Task.sleep(for: .seconds(2))
                copied = false
            case .failure(.tooLarge):
                alertFailure = NSLocalizedString(
                    "settings.log.copy.too_large", comment: "")
            case .failure(.unreadable):
                alertFailure = NSLocalizedString(
                    "settings.log.copy.failed", comment: "")
            }
        }
    }

    private enum CopyFailure: Error, Sendable {
        case tooLarge
        case unreadable
    }

    private func clearLog() {
        if SystemLogFile.clear(at: logURL) {
            startReload()
        } else {
            // Reload too: remove may have succeeded while the fresh
            // header failed, and stale text must not linger.
            alertFailure = NSLocalizedString(
                "settings.log.clear.failed", comment: "")
            startReload()
        }
    }
}
