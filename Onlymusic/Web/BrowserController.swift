import Network
import SafariServices
import UIKit
import WebKit

/// Root view hosting the single YouTube Music web view.
final class BrowserRootView: UIView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// Owns the single `WKWebView` that displays `music.youtube.com`.
///
/// Onlymusic is web-native: YouTube Music's own mobile web app is the entire UI (home,
/// search, library, queue, player bar) and these injected scripts add the capabilities the
/// page cannot provide on a phone browser:
///  - `adblock.js` prunes ad metadata from InnerTube responses before the player reads it;
///  - `background.js` + `BackgroundPlaybackKeeper` keep playback alive in the background and
///    cooperate with lock-screen remote commands (`WebFallbackRemoteControl`);
///  - `music.js` handles YouTube Music specifics (idle prompt, `_lact`, playerApi transport);
///  - `ui-cleanup.js` hides promo banners and "Open in app" links.
///
/// There is deliberately no second web view, no native tab bar, no custom queue and no
/// native AVPlayer here yet. See docs/ARCHITECTURE.md §8 for the planned native audio phase.
@MainActor
final class BrowserController: NSObject {
    static let startURL = URL(string: "https://music.youtube.com/")!
    private static let allowedSchemes: Set<String> = ["http", "https", "about", "blob", "data"]
    /// Hosts that would take the user out of the music experience (App Store / Play Store
    /// "get the app" links promoted on the mobile page).
    private static let blockedHostSuffixes: [String] = [
        "apps.apple.com", "itunes.apple.com", "play.google.com"
    ]

    let rootView = BrowserRootView()
    let webView: WKWebView

    /// Set by `BrowserModel`: presents the hidden diagnostics sheet.
    var onHiddenDiagnosticsGesture: (() -> Void)?

    private let diagnostics: DiagnosticsStore
    private let scriptLoader = ScriptLoader()
    private var backgroundKeeper: BackgroundPlaybackKeeper!
    private var native: NativePlayback!
    private var ruleList: WKContentRuleList?

    private var recovery: PageRecovery!
    private let offlineView = OfflineView()
    private let pathMonitor = NWPathMonitor()
    private var failedURL: URL?
    private var hasLoadedPage = false

    init(diagnostics: DiagnosticsStore) {
        self.diagnostics = diagnostics
        let configuration = WebViewConfigurationBuilder.makeConfiguration(scriptLoader: scriptLoader)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        self.webView = webView
        super.init()

        // Keeps web audio alive in the background and owns the lock-screen controls.
        backgroundKeeper = BackgroundPlaybackKeeper(
            webViewProvider: { [weak self] in self?.webView },
            diagnostics: diagnostics
        )

        native = NativePlayback(webView: webView, diagnostics: diagnostics)
        native.onRelease = { [weak self] in self?.backgroundKeeper.nativeDidRelease() }
        backgroundKeeper.nativeReleasedAt = { [weak self] in self?.native.releasedAt ?? .distantPast }
        backgroundKeeper.nativeOwnsPlayback = { [weak self] in self?.native.ownsPlayback ?? false }

        recovery = PageRecovery(webView: webView, diagnostics: diagnostics) { [weak self] in
            self?.backgroundKeeper.pageDidRestore()
        }

        configuration.userContentController.add(
            WeakScriptMessageHandler(self),
            name: WebViewConfigurationBuilder.bridgeName
        )
        configure(webView)

        rootView.backgroundColor = .black
        webView.frame = rootView.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rootView.addSubview(webView)

        installOfflineView()
        installHiddenDiagnosticsGesture()
        loadStartPage()
    }

    private func configure(_ wv: WKWebView) {
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.overrideUserInterfaceStyle = .dark
        #if DEBUG
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        #endif
    }

    /// Compiles/loads the ad-blocking rule list first, then loads YouTube Music's mobile web app.
    private func loadStartPage() {
        ContentRuleStore.load { [weak self] ruleList, ruleCount in
            Task { @MainActor in
                guard let self else { return }
                if let ruleList {
                    self.ruleList = ruleList
                    self.webView.configuration.userContentController.add(ruleList)
                    self.diagnostics.setContentRules(.active(ruleCount: ruleCount))
                } else {
                    self.diagnostics.setContentRules(.failed)
                }
                self.webView.load(URLRequest(url: Self.startURL))
            }
        }
    }

    func reload() {
        _ = native.pageLost()
        if !offlineView.isHidden {
            retryFailedLoad()
        } else if webView.url == nil {
            webView.load(URLRequest(url: Self.startURL))
        } else {
            webView.reload()
        }
    }

    // MARK: Native stream test (docs/NATIVE_AUDIO.md, N0)

    /// Checks the loaded track's streams, from the page and from one request of our own.
    /// Playback is not touched.
    func runStreamProbe() async {
        guard diagnostics.beginStreamProbe() else { return }
        guard let track = await loadedTrack() else {
            diagnostics.endStreamProbe(nil)
            return
        }
        let app = await StreamProbe.run(videoId: track.page.videoId)
        diagnostics.endStreamProbe(.init(title: track.title, vpn: usesVPN, page: track.page, app: app))
    }

    private var usesVPN: Bool { pathMonitor.currentPath.usesInterfaceType(.other) }

    private func loadedTrack() async -> (page: StreamProbe.Page, title: String, artist: String)? {
        let script = "(function(){try{var m=window.__onlymusic,s=m.getState();return JSON.stringify({probe:m.streamProbe(),title:s.title,artist:s.artist});}catch(e){return '';}})()"
        struct Answer: Decodable { let probe: String; let title: String; let artist: String }
        guard let text = try? await webView.evaluateJavaScript(script) as? String,
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(text.utf8)),
              let page = try? JSONDecoder().decode(StreamProbe.Page.self, from: Data(answer.probe.utf8)),
              page.videoId.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { return nil }
        return (page, answer.title, answer.artist)
    }

    // MARK: Native playback (docs/NATIVE_AUDIO.md, N1)

    /// Plays the loaded track natively, or gives the sound back to the web player.
    func toggleNative() {
        guard diagnostics.playbackOwner == .web else {
            native.returnToWeb()
            return
        }
        Task {
            guard let track = await loadedTrack() else {
                diagnostics.nativeNote = "No track is loaded. Play one first."
                return
            }
            await native.start(page: track.page, title: track.title, artist: track.artist, vpn: usesVPN)
        }
    }

    // MARK: Offline

    private func installOfflineView() {
        offlineView.frame = rootView.bounds
        offlineView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        offlineView.isHidden = true
        offlineView.onRetry = { [weak self] in self?.retryFailedLoad() }
        rootView.addSubview(offlineView)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, !self.offlineView.isHidden else { return }
                self.retryFailedLoad()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Onlymusic.path"))
    }

    private func retryFailedLoad() {
        webView.load(URLRequest(url: failedURL ?? Self.startURL))
    }

    // MARK: External links

    /// YouTube and Google sign-in / consent hosts stay in the web view.
    private func isInternalHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return true }
        if ["youtube.com", "youtu.be", "youtube-nocookie.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        // accounts.google.com plus the country domains sign-in bounces through.
        return host.range(of: #"^(accounts|consent|myaccount|gds)\.google\.[a-z]{2,3}(\.[a-z]{2})?$"#,
                          options: .regularExpression) != nil
    }

    private func openExternally(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var presenter = rootView.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        diagnostics.appendLog(script: "web", level: "info", message: "opened external link (\(url.host ?? "-"))")
        presenter.present(SFSafariViewController(url: url), animated: true)
    }

    private func isBlockedExternalHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return Self.blockedHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    // MARK: Hidden diagnostics gesture (three-finger double tap)

    private func installHiddenDiagnosticsGesture() {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleHiddenDiagnosticsGesture(_:)))
        gesture.numberOfTouchesRequired = 3
        gesture.numberOfTapsRequired = 2
        #if DEBUG
        // Simulator tools can only make a two-finger tap.
        if ProcessInfo.processInfo.environment["ONLYMUSIC_EASY_DIAGNOSTICS"] == "1" {
            gesture.numberOfTouchesRequired = 2
            gesture.numberOfTapsRequired = 1
        }
        #endif
        gesture.cancelsTouchesInView = false
        gesture.delaysTouchesBegan = false
        gesture.delaysTouchesEnded = false
        gesture.delegate = self
        rootView.addGestureRecognizer(gesture)
    }

    @objc private func handleHiddenDiagnosticsGesture(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        Log.diagnostics.info("hidden diagnostics gesture recognised")
        onHiddenDiagnosticsGesture?()
    }
}

// MARK: - WKNavigationDelegate

extension BrowserController: WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        guard Self.allowedSchemes.contains(scheme) else {
            // Never hand off to the native YouTube Music app, Safari, Google Chrome, or a
            // custom URL scheme the page tries to open.
            Log.web.info("cancelled navigation to scheme \(scheme, privacy: .public)")
            diagnostics.appendLog(script: "web", level: "info", message: "cancelled \(scheme) navigation")
            decisionHandler(.cancel)
            return
        }
        if isBlockedExternalHost(url) {
            // "Get the app" links to the App Store / Play Store stay out of the shell.
            diagnostics.appendLog(script: "web", level: "debug", message: "blocked external host \(url.host ?? "-")")
            decisionHandler(.cancel)
            return
        }
        // Only tapped links are redirected: sign-in redirects and form posts stay untouched.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame == true,
           ["http", "https"].contains(scheme) {
            if !isInternalHost(url) {
                decisionHandler(.cancel)
                openExternally(url)
                return
            }
            if url.host != webView.url?.host {
                // Loading it ourselves stops iOS handing the tap to the native app.
                decisionHandler(.cancel)
                webView.load(navigationAction.request)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        diagnostics.appendLog(script: "web", level: "warn", message: "web content process terminated; reloading")
        if let event = native.pageLost() { recovery.note(event) }
        recovery.recover(fallback: Self.startURL)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        diagnostics.notePageFinished(url: webView.url?.absoluteString)
        hasLoadedPage = true
        offlineView.isHidden = true
        failedURL = nil
        recovery.pageDidFinish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Log.web.error("navigation failed: \(error.localizedDescription, privacy: .public)")
        diagnostics.appendLog(script: "web", level: "error", message: "navigation failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Cancelled navigations (our own scheme/host cancellations) are not failures.
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        Log.web.error("provisional navigation failed: \(error.localizedDescription, privacy: .public)")
        diagnostics.appendLog(script: "web", level: "error", message: "load failed: \(error.localizedDescription)")
        // With a page already on screen, keep it. Otherwise say why the screen is empty.
        if !hasLoadedPage || webView.url == nil {
            failedURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? Self.startURL
            offlineView.isHidden = false
        }
    }
}

// MARK: - WKUIDelegate

extension BrowserController: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Only popups (`target="_blank"`, `window.open`) with no target frame reach this delegate.
        guard navigationAction.targetFrame == nil, let url = navigationAction.request.url else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard Self.allowedSchemes.contains(scheme), !isBlockedExternalHost(url) else {
            Log.web.info("cancelled popup to \(url.host ?? scheme, privacy: .public)")
            return nil
        }
        // Ignore the initial about:blank window some popups open before navigating: loading it in
        // the main web view would replace the current page with a blank one.
        if scheme == "about" { return nil }
        if !isInternalHost(url) {
            openExternally(url)
            return nil
        }
        // Google sign-in and other popups open in the same web view (single-view shell).
        Log.web.info("popup loaded in same web view: \(url.host ?? "-", privacy: .public)")
        diagnostics.appendLog(script: "web", level: "info", message: "popup loaded in same web view (\(url.host ?? "-"))")
        webView.load(URLRequest(url: url))
        return nil
    }
}

// MARK: - WKScriptMessageHandler

extension BrowserController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == WebViewConfigurationBuilder.bridgeName else { return }
        guard let bridgeMessage = BridgeMessage(body: message.body) else {
            Log.bridge.error("undecodable bridge payload: \(String(describing: message.body), privacy: .public)")
            return
        }
        if case let .player(event) = bridgeMessage, message.frameInfo.isMainFrame {
            recovery.note(event)
            if event.event == "progress" { return }
        }
        if case let .pagePlaying(videoId, untouched) = bridgeMessage, message.frameInfo.isMainFrame {
            native.pageStarted(videoId: videoId, untouched: untouched)
        }
        if case let .nativeCommand(action, time) = bridgeMessage, message.frameInfo.isMainFrame {
            native.pageCommand(action, time: time)
        }
        diagnostics.record(bridgeMessage)
    }
}

// MARK: - UIGestureRecognizerDelegate

extension BrowserController: UIGestureRecognizerDelegate {
    /// The hidden three-finger double tap must not block YouTube Music's own taps and scroll gestures.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
