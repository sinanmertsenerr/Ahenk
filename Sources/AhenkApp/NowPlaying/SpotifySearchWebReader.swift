import AhenkKit
import AppKit
import WebKit

/// Reads Spotify's search page in a web view that is never shown: no
/// window, no account, nothing kept on disk, nothing played. The page
/// stays open while somebody searches: the first search loads it (a second
/// or two), every one after that is asked inside it, by the page's own
/// router, and read from the page's own answer (a fraction of a second).
/// One search at a time; the web view is let go three minutes after the
/// last one, so its processes do not stay around.
final class SpotifySearchWebReader: SpotifySearchPageReading {
    func rows(for url: URL) async -> [SpotifySearchRow]? {
        await Session.shared.rows(for: url)
    }

    func prepare() {
        Task { @MainActor in Session.shared.prepare() }
    }

    @MainActor
    private final class Session: NSObject, WKNavigationDelegate {
        static let shared = Session()

        /// How long the page gets to list its songs.
        static let timeout: TimeInterval = 10
        /// A search asked in the open page gets this long before the page
        /// is loaded anew.
        static let inPageTimeout: TimeInterval = 4
        /// The page's own question asked again gets this long.
        static let askTimeout: TimeInterval = 2.5
        static let pollInterval: Duration = .milliseconds(40)
        /// The rows a freshly loaded page draws are read from here on, when
        /// its own answer was not kept.
        static let drawnAfter: TimeInterval = 3
        /// The page stays open this long after a search (the next one is
        /// often seconds away).
        static let keepAlive: TimeInterval = 180
        static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

        private let log = AhenkLogger(category: "catalog")
        private var webView: WKWebView?
        private var last: Task<Void, Never>?
        private var release: Task<Void, Never>?
        /// The load of the search that is being read, and whether its page
        /// has replaced the one before it.
        private var current: WKNavigation?
        private var committed = false
        private var failed = false
        /// Spotify's search page is open in the web view: the next search
        /// is asked inside it.
        private var isOpen = false
        /// The load of the page opened ahead of a search.
        private var preparing: WKNavigation?

        func rows(for url: URL) async -> [SpotifySearchRow]? {
            let previous = last
            let task = Task { @MainActor () -> [SpotifySearchRow]? in
                await previous?.value
                return await self.read(url)
            }
            last = Task { _ = await task.value }
            // A search that was typed on is not read (nor waited for).
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }

        private func read(_ url: URL) async -> [SpotifySearchRow]? {
            guard url.host == SpotifySearchPage.host, !Task.isCancelled, let term = SpotifySearchPage.term(of: url) else { return nil }
            release?.cancel()
            defer { scheduleRelease() }
            let webView = self.webView ?? makeWebView()
            self.webView = webView
            let started = Date()
            func took() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
            // In the page that is open, the page's own question is asked
            // again with these words: one request, no interface.
            if isOpen, await evaluate(SpotifySearchPage.askScript(term: term), in: webView) as? Bool == true {
                while Date().timeIntervalSince(started) < Self.askTimeout {
                    try? await Task.sleep(for: Self.pollInterval)
                    if Task.isCancelled { return nil }
                    if let rows = await answer(for: term, in: webView) {
                        log.info("Spotify's search answered in \(took()) ms (asked in the open page)")
                        return rows
                    }
                    if await evaluate(SpotifySearchPage.refusedScript(term: term), in: webView) as? Bool == true { break }
                }
            }
            guard !Task.isCancelled else { return nil }
            // Else its own router goes to the search and its own answer is
            // read. Still nothing is loaded.
            if isOpen, await evaluate(SpotifySearchPage.goScript(to: url), in: webView) as? Bool == true {
                let routed = Date()
                while Date().timeIntervalSince(routed) < Self.inPageTimeout {
                    try? await Task.sleep(for: Self.pollInterval)
                    if Task.isCancelled { return nil }
                    if let rows = await answer(for: term, in: webView) {
                        log.info("Spotify's search page answered in \(took()) ms (in the open page)")
                        return rows
                    }
                }
                log.info("The open Spotify page did not answer the search in \(Int(Self.inPageTimeout)) s; loading it anew")
            }
            guard !Task.isCancelled else { return nil }
            isOpen = false
            failed = false
            committed = false
            let loadStarted = Date()
            current = webView.load(URLRequest(url: url, timeoutInterval: Self.timeout))
            defer { current = nil }
            while Date().timeIntervalSince(loadStarted) < Self.timeout, !failed {
                try? await Task.sleep(for: Self.pollInterval)
                // A search that was typed on: the page is left to finish
                // loading, so the next one finds it open.
                if Task.isCancelled {
                    preparing = current
                    return nil
                }
                // The page of this search, not the one before it.
                guard committed, webView.url?.path.contains("/search/") == true else { continue }
                if let rows = await answer(for: term, in: webView) {
                    log.info("Spotify's search page answered in \(took()) ms")
                    isOpen = true
                    return rows
                }
                // Its answer could not be kept (a page that changed): the
                // rows it draws, once it has had time to draw them.
                if Date().timeIntervalSince(loadStarted) > Self.drawnAfter,
                   let text = await evaluate(SpotifySearchPage.readScript, in: webView) as? String,
                   let rows = SpotifySearchPage.rows(fromJSON: text), !rows.isEmpty {
                    log.info("Spotify's search page answered in \(took()) ms (read from its rows)")
                    isOpen = true
                    return rows
                }
            }
            log.notice("Spotify's search page listed no songs in \(Int(Date().timeIntervalSince(loadStarted))) s\(failed ? " (it did not load)" : "")")
            webView.loadHTMLString("", baseURL: nil)
            return nil
        }

        /// What the page itself was answered for `term` (see
        /// `SpotifySearchPage.answerHookScript`); `nil` while it has none.
        private func answer(for term: String, in webView: WKWebView) async -> [SpotifySearchRow]? {
            guard let text = await evaluate(SpotifySearchPage.answerScript(term: term), in: webView) as? String else { return nil }
            return SpotifySearchPage.rows(fromJSON: text)
        }

        /// Opens the search page before the first search, so that one is
        /// asked in the open page too.
        func prepare() {
            guard !isOpen, current == nil, preparing == nil else { return }
            release?.cancel()
            let webView = self.webView ?? makeWebView()
            self.webView = webView
            preparing = webView.load(URLRequest(url: SpotifySearchPage.warmUpURL, timeoutInterval: Self.timeout))
            scheduleRelease()
        }

        private func makeWebView() -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.userContentController.addUserScript(
                WKUserScript(source: SpotifySearchPage.answerHookScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
            let frame = NSRect(x: 0, y: 0, width: 1200, height: 900)
            let webView = WKWebView(frame: frame, configuration: configuration)
            webView.customUserAgent = Self.userAgent
            webView.navigationDelegate = self
            return webView
        }

        private func letGo() {
            webView?.navigationDelegate = nil
            webView?.stopLoading()
            webView = nil
            isOpen = false
            preparing = nil
        }

        private func evaluate(_ script: String, in webView: WKWebView) async -> Any? {
            await withCheckedContinuation { continuation in
                webView.evaluateJavaScript(script) { value, _ in
                    nonisolated(unsafe) let value = value
                    continuation.resume(returning: value)
                }
            }
        }

        private func scheduleRelease() {
            release?.cancel()
            release = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.keepAlive))
                guard !Task.isCancelled else { return }
                self?.letGo()
            }
        }

        // MARK: WKNavigationDelegate

        /// Only Spotify's own pages load in the main frame; a link that
        /// leads elsewhere is not followed.
        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard navigationAction.targetFrame?.isMainFrame != false else {
                decisionHandler(.allow)
                return
            }
            let url = navigationAction.request.url
            let allowed = url?.host == SpotifySearchPage.host || url?.scheme == "about"
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if navigation === current { committed = true }
        }

        /// The page opened ahead of a search is there.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === preparing else { return }
            preparing = nil
            if current == nil, webView.url?.host == SpotifySearchPage.host { isOpen = true }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === current { failed = true }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === current { failed = true }
        }
    }
}
