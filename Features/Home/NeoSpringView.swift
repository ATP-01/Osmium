// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Nouvborne/Ketamine's GPL-3.0 respring implementation.
// Original WebKit technique: neonmodder123; Swift implementation: skadz108.
// NeoSpring project: https://github.com/rooootdev/neospring
// GestaltX changes (2026): corrected raw-string HTML escaping and random-data
// request size; added cancellation, timeout and Simulator exclusion.
// Osmium 0.3.6: ported from GestaltX NeoSpringView.swift unchanged in
// mechanism; strings localized via Osmium string packs. Replaces the
// SBSRelaunchAction route, which FrontBoard silently ignored on a
// certificate-signed install (device-verified failure 2026-12-27).
import SwiftUI
import WebKit
import QuartzCore

struct NeoSpringView: View {
    /// Single source of truth for the attempt. Separate running /
    /// timedOut / hasStarted flags let a late `started` resurrect the
    /// WebView (and re-run the payload) after `failed` had already
    /// shown the timeout state; with one phase, transitions only move
    /// forward and `.finished` is terminal — its timeout task returns
    /// immediately and the WebView is gone, so nothing re-runs.
    private enum Phase {
        /// WebView loading / payload JS not yet dispatched.
        case waiting
        /// Payload JS dispatched (start confirmed, or WebContent died
        /// after dispatch, which is the payload working, not a
        /// failure). Entered at dispatch, not at the evaluate
        /// callback: the payload's double-rAF can set `srcdoc` and
        /// start its interval before that callback returns, so
        /// waiting out the 10s load timeout here would dismantle a
        /// live payload whose start was never reported.
        case running
        /// Timed out, failed, or cancelled. Terminal and pinned:
        /// late dispatched/started/failed callbacks and stale
        /// timeout tasks cannot move the phase out of `.finished`,
        /// so a dismantled WebView is never resurrected.
        case finished
    }

    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .waiting
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if !targetEnvironment(simulator)
            if phase != .finished {
                NeoSpringWebView(
                    dispatched: { if phase == .waiting { phase = .running } },
                    started: { if phase == .waiting { phase = .running } },
                    // Pre-dispatch failures only: after dispatch the
                    // coordinator never calls failed (an evaluate
                    // error there may be WebContent dying under the
                    // payload, Grok R2 Med5); the running timeout
                    // or user cancel ends a dispatched attempt.
                    failed: { if phase == .waiting { phase = .finished } }
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            #endif
            VStack(spacing: 18) {
                if phase != .finished { ProgressView().tint(.white).controlSize(.large) }
                Text(LocalizedStringKey(phase == .finished ? "home.respring.timeout.title" : "home.respring.running.title")).font(.headline)
                Text(LocalizedStringKey(phase == .finished ? "home.respring.timeout.message" : "home.respring.running.message"))
                    .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.65))
                Button(LocalizedStringKey(phase == .finished ? "common.close" : "common.cancel")) {
                    phase = .finished
                    dismiss()
                }
                    .buttonStyle(.bordered).tint(.white).padding(.top, 8)
            }.foregroundStyle(.white).padding(32).frame(maxWidth: 440)
        }
        .task(id: phase) {
            #if targetEnvironment(simulator)
            phase = .finished
            #else
            // `.finished` never re-runs anything: no WebView, no sleep.
            guard phase != .finished else { return }
            // Pin this task to the phase it timed: dispatch restarts
            // the task with the 20s running budget, and a stale task
            // whose sleep completes after the phase moved must not
            // finish (or resurrect) anything.
            let timedPhase = phase
            do {
                try await Task.sleep(for: .seconds(timedPhase == .running ? 20 : 10))
                if phase == timedPhase { phase = .finished }
            } catch { /* Phase changed; the new task owns the timeout. */ }
            #endif
        }
    }
}
private struct NeoSpringWebView: UIViewRepresentable {
    let dispatched: @MainActor () -> Void
    let started: @MainActor () -> Void
    let failed: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(dispatched: dispatched, started: started, failed: failed)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .nonPersistent()
        let view = VisibleWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = context.coordinator
        view.becameVisible = { [weak view, weak coordinator = context.coordinator] in
            if let view { coordinator?.startIfReady(view) }
        }
        view.loadHTMLString(Self.document, baseURL: nil)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.startIfReady(view) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        (view as? VisibleWebView)?.becameVisible = nil
        // Sequenced teardown in the coordinator: stopNeoSpring()
        // (generation++, clear srcdoc) first, about:blank only from
        // its completion. Loading about:blank immediately is an
        // async navigation commit — under payload pressure the
        // iframe interval keeps running until it lands — and firing
        // the stop evaluation and the blank load back-to-back races
        // them, so the stop script can land on the blank document
        // while the payload document was never told to stop.
        coordinator.teardown(view)
    }

    private final class VisibleWebView: WKWebView {
        var becameVisible: (@MainActor () -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); becameVisible?() }
        override func layoutSubviews() { super.layoutSubviews(); becameVisible?() }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let dispatched: @MainActor () -> Void
        private let started: @MainActor () -> Void
        private let failed: @MainActor () -> Void
        private var loaded = false
        private var requested = false
        /// JS actually dispatched. Termination/navigation errors
        /// before dispatch are not the payload working.
        private var jsDispatched = false
        private var stopped = false
        /// WebContent died after the payload start was requested. That
        /// is the payload applying pressure, not a load failure, so it
        /// must not fail the attempt; the view's timeout decides.
        private var terminatedAfterRequest = false
        /// One reload is allowed if WebContent dies before the payload
        /// was ever requested; a second pre-start death is a failure.
        private var reloadAttempted = false
        private var pendingTask: Task<Void, Never>?

        init(
            dispatched: @escaping @MainActor () -> Void,
            started: @escaping @MainActor () -> Void,
            failed: @escaping @MainActor () -> Void
        ) {
            self.dispatched = dispatched; self.started = started; self.failed = failed
        }

        func stop() {
            stopped = true
            pendingTask?.cancel()
            pendingTask = nil
        }

        /// Dismantle teardown, sequenced so the payload is told to
        /// stop before the document is replaced: `stopNeoSpring()`
        /// bumps the JS generation (invalidating a pending double-rAF
        /// payload injection), marks the page stopped so a late start
        /// cannot re-arm it, and clears the iframe `srcdoc`, which
        /// destroys the payload document and its interval. Only then
        /// — from the evaluation completion, success or error — load
        /// about:blank. If WebContent already terminated, the
        /// completion still fires with an error and the blank load
        /// proceeds; if the view deallocates first, its page is
        /// destroyed with it, so the payload cannot outlive either
        /// path. `stopped` is pinned first, so no late callback can
        /// report dispatched/started/failed after teardown.
        func teardown(_ webView: WKWebView) {
            stop()
            webView.stopLoading()
            webView.evaluateJavaScript("window.stopNeoSpring?.()") { [weak webView] _, _ in
                guard let webView, let blank = URL(string: "about:blank") else { return }
                webView.load(URLRequest(url: blank))
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            startIfReady(webView)
        }
        func startIfReady(_ webView: WKWebView) {
            guard loaded, !requested, !stopped, webView.window != nil,
                  webView.bounds.width > 0, webView.bounds.height > 0 else { return }
            requested = true
            // Start after attachment and a layout/render opportunity, rather than
            // during makeUIView while WebKit still has a zero-sized surface.
            pendingTask = Task { @MainActor [weak self, weak webView] in
                // `loaded` re-checked here: WebContent can die
                // between startIfReady latching `requested` and
                // this task running; the termination handler
                // sets loaded=false and queues the one reload,
                // and dispatching into the dead document would
                // latch jsDispatched so the reload's real start
                // (and a second death) read as payload pressure
                // instead of a fresh attempt.
                guard let self, let webView, !self.stopped,
                      self.loaded,
                      webView.window != nil else {
                    // Never dispatched: unlatch so a later
                    // updateUIView/visibility can retry instead of
                    // waiting out the timeout with requested stuck.
                    self?.requested = false
                    return
                }
                webView.setNeedsLayout()
                webView.layoutIfNeeded()
                CATransaction.flush()
                self.jsDispatched = true
                // Move to `.running` (20s budget) at dispatch, before
                // the evaluate callback: the payload can be live in
                // the iframe while that callback is still queued, and
                // the 10s waiting timeout must not dismantle it
                // unreported. A genuine evaluate error still fails
                // the attempt from `.running` below.
                self.dispatched()
                webView.evaluateJavaScript("window.startNeoSpring()") { [weak self] _, error in
                    guard let self, !self.stopped else { return }
                    if error == nil || self.terminatedAfterRequest {
                        // An evaluation error after WebContent already
                        // terminated is the termination surfacing here,
                        // not a failed start.
                        self.started()
                        return
                    }
                    // Evaluate error after dispatch, termination
                    // callback not yet seen (Grok R2 Med5): the
                    // payload's double-rAF may already be pressuring
                    // WebContent and this error is it dying, with
                    // webViewWebContentProcessDidTerminate queued
                    // behind this callback. Failing now dismantles
                    // a live payload and cancels the respring.
                    // Defer past the next runloop turns: if
                    // termination lands, it reports started; if it
                    // never does, stay in `.running` — only the
                    // 20s timeout or user cancel finishes a
                    // dispatched attempt, never this error.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(300))
                        guard let self, !self.stopped else { return }
                        if self.terminatedAfterRequest {
                            self.started()
                        }
                    }
                }
            }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }
        private func navigationFailed(_ error: Error) {
            // Once the payload start is requested, navigation errors
            // (including ones the payload itself provokes) do not fail
            // the attempt; only the timeout ends it. A cancelled load
            // is our own reload/stop superseding the previous one.
            guard !stopped, !jsDispatched else { return }
            if (error as NSError).code == NSURLErrorCancelled { return }
            failed()
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !stopped else { return }
            if jsDispatched {
                // The payload is designed to crash WebContent / force a
                // respring; termination here may be it working. Report
                // started (extends the wait to the running timeout) and
                // let that timeout — never this callback — end it.
                terminatedAfterRequest = true
                started()
                return
            }
            // Died before the payload ever ran: one delayed reload,
            // then a second pre-start termination is a real failure.
            guard !reloadAttempted else { failed(); return }
            reloadAttempted = true
            loaded = false
            requested = false
            pendingTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let webView, !self.stopped, !Task.isCancelled else { return }
                webView.loadHTMLString(NeoSpringWebView.document, baseURL: nil)
            }
        }
    }
    private static let document = #"""
    <!DOCTYPE html>
    <html>
      <head><meta name="viewport" content="width=device-width,initial-scale=1"><style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#000}iframe{position:fixed;inset:0;width:100%;height:100%;border:0}</style></head>
      <body>
        <iframe id="frame" srcdoc="" sandbox="allow-forms allow-modals allow-orientation-lock allow-pointer-lock allow-popups allow-presentation allow-scripts"></iframe>
        <script>
          const frame = document.getElementById('frame');
          const payload = `
            <html>
              <body>
                <script>
                  const container = document.createElement('div');
                  container.style.cssText = 'perspective: 1px; perspective-origin: 9999999% 9999999%;';
                  document.body.appendChild(container);

                  for (let i = 0; i < 500; i++) {
                    const layer = document.createElement('div');
                    layer.style.cssText = 'position: absolute; width: 100vw; height: 100vh; backdrop-filter: blur(100px); -webkit-backdrop-filter: blur(100px); transform: translate3d(100000px, 100000px, ' + i + 'px) rotateY(90deg);';
                    container.appendChild(layer);
                  }

                  setInterval(() => {
                    try {
                      if (typeof navigator.share === 'function') {
                        navigator.share({ title: 'R', text: 'R'.repeat(100000) }).catch(() => {});
                      }
                    } catch (_) {}
                    const bytes = new Uint8Array(1024 * 1024 * 10);
                    crypto.getRandomValues(bytes.subarray(0, 65536));
                  }, 0);
                <\/script>
              </body>
            </html>
          `;
          let started = false;
          let stopped = false;
          let generation = 0;
          window.startNeoSpring = () => {
            if (started || stopped) return false;
            started = true;
            const run = ++generation;
            requestAnimationFrame(() => requestAnimationFrame(() => {
              if (started && !stopped && generation === run) frame.srcdoc = payload;
            }));
            return true;
          };
          window.stopNeoSpring = () => {
            // Terminal: generation++ invalidates a pending double-rAF
            // injection, clearing srcdoc destroys the payload
            // document/interval, and `stopped` keeps a late start
            // evaluation from re-arming this page after teardown.
            stopped = true;
            started = false;
            generation++;
            frame.srcdoc = '';
          };
        </script>
      </body>
    </html>
    """#
}
