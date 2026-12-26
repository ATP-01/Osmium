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

    /// One O_APPEND line for events that must not vanish silently
    /// (e.g. a skipped backend reset). Best-effort, never throws.
    static func appendLine(_ line: String) {
        guard let documents = defaultDocumentsURL else { return }
        let url = url(documentsRootURL: documents)
        let text = "[osmium] \(line)\n"
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        text.withCString { base in
            var offset = 0
            let total = strlen(base)
            while offset < total {
                let written = write(
                    fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                offset += written
            }
        }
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
    static func clear(
        at url: URL, isSessionLog: Bool = true
    ) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return false
            }
        }
        let written = appendSessionHeader(to: url)
        if written, isSessionLog {
            // The fresh segment already carries this session's
            // header: latch so a later appendSessionHeaderOnce
            // retry (launch appends having failed) does not drop a
            // second header mid-segment.
            headerLock.lock()
            headerWritten = true
            headerLock.unlock()
        }
        return written
    }

    struct TailScan: Sendable {
        var exists: Bool
        var text: String
        var totalLines: Int
        var renderedLines: Int
        var byteTruncated: Bool
        /// Open/read failed on a file that exists: the text (if
        /// any) is partial and must not pose as complete/missing.
        var readFailed: Bool = false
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
            let exists = FileManager.default.fileExists(atPath: url.path)
            return TailScan(exists: exists, text: "", totalLines: 0,
                            renderedLines: 0, byteTruncated: false,
                            readFailed: exists)
        }
        defer { try? handle.close() }
        var newlineCount = 0
        var tailNewlines = 0
        var tail = Data()
        var lastByte: UInt8?
        var byteTruncated = false
        // True while `tail` begins mid-line (the byte cap dropped
        // a partial line with no newline in the window): bytes up
        // to the next newline are still that line's tail and must
        // never render as a line of their own.
        var tailStartsMidLine = false
        var readFailed = false
        while true {
            let chunk: Data
            do {
                guard let next = try handle.read(upToCount: 262_144),
                    !next.isEmpty else { break }
                chunk = next
            } catch {
                readFailed = true
                break
            }
            if Task.isCancelled {
                return TailScan(exists: false, text: "", totalLines: 0,
                                renderedLines: 0, byteTruncated: false)
            }
            let chunkNewlines = chunk.filter { $0 == 0x0A }.count
            newlineCount += chunkNewlines
            tailNewlines += chunkNewlines
            lastByte = chunk.last
            tail.append(chunk)
            if tailStartsMidLine,
                let newline = tail.firstIndex(of: 0x0A) {
                tail.removeSubrange(tail.startIndex...newline)
                tailNewlines -= 1
                tailStartsMidLine = false
            }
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
                    tailStartsMidLine = false
                } else {
                    // No newline in the window: the slice is the
                    // middle of one enormous line (possibly split
                    // mid-scalar). Drop it instead of rendering a
                    // partial line as "last 1 of 1"; the slice
                    // never starts at file offset 0 here because
                    // tail.count > byteCap.
                    slice = Data()
                    tailStartsMidLine = true
                }
                // Incremental recount: only the dropped prefix is
                // scanned, so recounting is O(file) overall
                // instead of rescanning the retained tail per
                // chunk. (The suffix slice itself still copies
                // up to byteCap per chunk in steady state.)
                if slice.isEmpty {
                    tailNewlines = 0
                } else {
                    let dropped = tail.prefix(tail.count - slice.count)
                    tailNewlines -= dropped.filter { $0 == 0x0A }.count
                }
                tail = slice
            }
        }
        if tailStartsMidLine {
            // The file ends inside the enormous line the byte cap
            // dropped; its remaining tail is not a rendered line.
            tail = Data()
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
            byteTruncated: byteTruncated, readFailed: readFailed)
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
    /// Persistent per-source mirror of failures: dismissing the
    /// popup must not erase the reason from the page, and one
    /// action's success/recovery may only clear its own reason —
    /// a single slot let a later failure be misattributed to (or
    /// erased by) an earlier source's state branch.
    @State private var inlineFailures: [InlineFailureSource: String] = [:]
    @State private var inlineFailureOrder: [InlineFailureSource] = []

    private var inlineFailure: String? {
        inlineFailureOrder.last.flatMap { inlineFailures[$0] }
    }
    private var inlineFailureSource: InlineFailureSource? {
        inlineFailureOrder.last
    }
    @State private var readFailed = false
    @State private var isLoading = true
    @State private var fileExists = false
    @State private var confirmClear = false
    @State private var copied = false
    @State private var copiedGeneration = 0
    @State private var reloadGeneration = 0
    /// Bumped only when new text is applied, so the representable
    /// never consumes a generation on the pre-reload text.
    @State private var textGeneration = 0
    @State private var isCopying = false
    @State private var isReloading = false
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
            } else if readFailed && renderedText.isEmpty {
                // The file exists but could not be read: never claim
                // it is empty once the alert is dismissed.
                ContentUnavailableView(
                    "settings.log.title",
                    systemImage: "exclamationmark.triangle",
                    description: Text(inlineFailures[.read]
                        ?? NSLocalizedString(
                            "settings.log.copy.failed", comment: ""))
                )
            } else if !fileExists
                || (renderedText.isEmpty && !byteTruncated
                    && totalLines == 0) {
                // A clear/copy failure can land here (remove
                // succeeded, fresh header failed): the persistent
                // reason must survive the popup dismissal instead
                // of the page claiming simply "no log yet".
                ContentUnavailableView(
                    "settings.log.empty.title",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(inlineFailure
                        ?? NSLocalizedString(
                            "settings.log.empty.message", comment: ""))
                )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if readFailed {
                        Text("settings.log.copy.failed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                    } else if renderedLines < totalLines || byteTruncated {
                        Text(
                            String(
                                format: NSLocalizedString(
                                    "settings.log.truncated_format",
                                    comment: ""),
                                renderedLines, totalLines)
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                    }
                    if let inlineFailure,
                        !(readFailed && inlineFailureSource == .read) {
                        Text(inlineFailure)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 12)
                    }
                    // UITextView, not one giant SwiftUI Text: a
                    // 3000-line selectable Text lays out as a blank
                    // page on device (0.3.4 log page was white even
                    // though the file had content).
                    LogTextView(
                        text: renderedText,
                        generation: textGeneration)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("settings.log.text")
                }
                .padding(.top, 8)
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
                .disabled(isCopying || isReloading || alertFailure != nil)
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
        .task {
            // Retry site for the session header: latch-on-success
            // only helps if something calls again after a failed
            // launch-time append. No-op once written.
            SystemLogFile.appendSessionHeaderOnce()
            await reload()
        }
        .onDisappear { reloadTask?.cancel() }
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
        isReloading = true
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
        else {
            // A superseded reload leaves the flag to its successor;
            // a cancelled current one must not wedge the menu.
            if generation == reloadGeneration { isReloading = false }
            return
        }
        isReloading = false
        fileExists = result.exists
        renderedText = result.text
        textGeneration += 1
        totalLines = result.totalLines
        renderedLines = result.renderedLines
        byteTruncated = result.byteTruncated
        let wasReadFailed = readFailed
        readFailed = result.readFailed
        isLoading = false
        if result.readFailed {
            presentFailure(NSLocalizedString(
                "settings.log.copy.failed", comment: ""), source: .read)
        } else if wasReadFailed {
            // Recovered read clears its own inline reason; a copy/
            // clear failure reason survives the reload it triggered.
            clearInlineFailure(source: .read)
        }
    }

    private func copyFullLog() {
        isCopying = true
        let url = logURL
        Task { @MainActor in
            // The log is unbounded; copying hundreds of MB into the
            // pasteboard risks jetsam. Share the file instead.
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> Result<String, CopyFailure> in
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                guard size <= 33_554_432 else { return .failure(.tooLarge) }
                guard let data = try? Data(contentsOf: url) else {
                    return .failure(.unreadable)
                }
                return .success(String(decoding: data, as: UTF8.self))
            }.value
            isCopying = false
            switch outcome {
            case .success(let text):
                clearInlineFailure(source: .copy)
                UIPasteboard.general.string = text
                copiedGeneration += 1
                let generation = copiedGeneration
                copied = true
                try? await Task.sleep(for: .seconds(2))
                // A re-copy inside the window owns the checkmark
                // now; the older task must not cut it short.
                if generation == copiedGeneration { copied = false }
            case .failure(.tooLarge):
                copied = false
                copiedGeneration += 1
                presentFailure(NSLocalizedString(
                    "settings.log.copy.too_large", comment: ""),
                    source: .copy)
            case .failure(.unreadable):
                copied = false
                copiedGeneration += 1
                presentFailure(NSLocalizedString(
                    "settings.log.copy.failed", comment: ""),
                    source: .copy)
            }
        }
    }

    private enum CopyFailure: Error, Sendable {
        case tooLarge
        case unreadable
    }

    private enum InlineFailureSource: Hashable {
        case read
        case copy
        case clear
    }

    private func presentFailure(
        _ message: String, source: InlineFailureSource
    ) {
        inlineFailures[source] = message
        inlineFailureOrder.removeAll { $0 == source }
        inlineFailureOrder.append(source)
        alertFailure = message
    }

    private func clearInlineFailure(source: InlineFailureSource) {
        guard let own = inlineFailures[source] else { return }
        // A successful retry inside the 600ms presentation delay
        // must not be followed by the queued failure popup —
        // unless another source failed with the same text and
        // still owns a reason.
        if alertFailure == own,
            !inlineFailures.contains(where: {
                $0.key != source && $0.value == own
            }) {
            alertFailure = nil
        }
        inlineFailures[source] = nil
        inlineFailureOrder.removeAll { $0 == source }
    }

    private func clearLog() {
        if SystemLogFile.clear(at: logURL) {
            clearInlineFailure(source: .clear)
            startReload()
        } else {
            // Reload too: remove may have succeeded while the fresh
            // header failed, and stale text must not linger.
            presentFailure(NSLocalizedString(
                "settings.log.clear.failed", comment: ""), source: .clear)
            startReload()
        }
    }
}


/// Read-only selectable monospaced log surface. Scrolls to the
/// bottom whenever new text arrives (tail view).
private struct LogTextView: UIViewRepresentable {
    let text: String
    /// Reload generation from the owner: identity without ever
    /// hashing/comparing the whole (multi-MB) string on the main
    /// thread (`hashValue` is a full scan).
    let generation: Int

    final class Coordinator {
        var lastGeneration = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TailScrollingTextView {
        let view = TailScrollingTextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textColor = .label
        view.backgroundColor = .systemBackground
        view.textContainerInset = UIEdgeInsets(
            top: 8, left: 12, bottom: 8, right: 12)
        view.alwaysBounceVertical = true
        return view
    }

    /// Take every point SwiftUI offers: without this the
    /// UITextView's intrinsic size collapses inside the VStack
    /// and internal scrolling never engages.
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: TailScrollingTextView,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width.flatMap {
                $0.isFinite && $0 > 0 ? $0 : nil
            } ?? 320,
            height: proposal.height.flatMap {
                $0.isFinite && $0 > 0 ? $0 : nil
            } ?? 400)
    }

    func updateUIView(_ view: TailScrollingTextView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.lastGeneration != generation else { return }
        coordinator.lastGeneration = generation
        view.text = text
        view.scrollToTailWhenLaidOut()
    }
}

/// UITextView that defers the tail scroll until it has real
/// bounds: `updateUIView` can run before layout (zero bounds),
/// where `layoutIfNeeded` + `scrollRangeToVisible` silently do
/// nothing and the log opens at the top instead of the tail.
private final class TailScrollingTextView: UITextView {
    private var pendingTailScroll = false

    func scrollToTailWhenLaidOut() {
        pendingTailScroll = true
        setNeedsLayout()
        layoutIfNeeded()
        performPendingTailScroll()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        performPendingTailScroll()
    }

    private func performPendingTailScroll() {
        guard pendingTailScroll,
              bounds.width > 0, bounds.height > 0
        else { return }
        pendingTailScroll = false
        let nsText = text as NSString
        guard nsText.length > 0 else { return }
        // Whole composed character: a length-1 range at the end
        // can split a surrogate pair / grapheme cluster.
        let last = nsText.rangeOfComposedCharacterSequence(
            at: nsText.length - 1)
        scrollRangeToVisible(last)
    }
}
