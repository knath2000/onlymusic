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
/// There is deliberately no second web view, no native tab bar and no custom queue screen: `NativePlayback`
/// plays the page's queue with AVPlayer (docs/ARCHITECTURE.md §8).
@MainActor
final class BrowserController: NSObject {
    static let startURL = URL(string: "https://music.youtube.com/")!
    let rootView = BrowserRootView()
    let webView: WKWebView
    private let page: PagePlayer

    /// Set by `BrowserModel`: presents the hidden diagnostics sheet.
    var onHiddenDiagnosticsGesture: (() -> Void)?

    private let diagnostics: DiagnosticsStore
    private let backgroundKeeper: BackgroundPlaybackKeeper
    private let native: NativePlayback
    let player: PlayerModel

    private let recovery: PageRecovery
    private let offlineView = OfflineView()
    private let pathMonitor = NWPathMonitor()
    private var failedURL: URL?
    private var hasLoadedPage = false
    /// iOS ended the page while native played with the app away.
    private var isPageGone = false
    private let appObservers = NotificationObservers()

    init(diagnostics: DiagnosticsStore) {
        self.diagnostics = diagnostics
        let configuration = WebViewConfigurationBuilder.makeConfiguration(scriptLoader: ScriptLoader())
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let page = PagePlayer(webView: webView)
        let native = NativePlayback(page: page, diagnostics: diagnostics)
        // Keeps web audio alive in the background and owns the lock-screen controls.
        let keeper = BackgroundPlaybackKeeper(page: page, native: native, diagnostics: diagnostics)
        native.onRelease = { [weak keeper] in keeper?.nativeDidRelease() }
        native.onRescue = { [weak keeper] in keeper?.nativeWillTake() }

        self.webView = webView
        self.page = page
        self.native = native
        player = PlayerModel(page: page, native: native) { [weak diagnostics] in
            diagnostics?.log($0, script: "player")
        }
        backgroundKeeper = keeper
        recovery = PageRecovery(webView: webView, page: page, diagnostics: diagnostics) { [weak keeper] in
            keeper?.pageDidRestore()
        }
        super.init()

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
        appObservers.add(UIApplication.didBecomeActiveNotification) { [weak self] _ in
            guard let self, self.isPageGone else { return }
            self.recoverPage()
        }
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
        Task { [weak self] in
            let (ruleList, ruleCount) = await ContentRuleStore.load()
            guard let self else { return }
            if let ruleList {
                self.webView.configuration.userContentController.add(ruleList)
                self.diagnostics.setContentRules(.active(ruleCount: ruleCount))
            } else {
                self.diagnostics.setContentRules(.failed)
            }
            self.webView.load(URLRequest(url: Self.startURL))
        }
    }

    func reload() {
        _ = native.pageLost()
        player.pageLost()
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
        let app = await MusicStreamResolver.resolve(videoId: track.page.videoId).answer
        diagnostics.endStreamProbe(.init(title: track.title, vpn: usesVPN, page: track.page, app: app))
    }

    private var usesVPN: Bool { pathMonitor.currentPath.usesInterfaceType(.other) }

    private func loadedTrack() async -> LoadedTrack? {
        await page.decode(LoadedTrack.self, from: .loadedTrack)
    }

    // MARK: Native playback (docs/NATIVE_AUDIO.md §5.3)

    func choosePlayer(native isNative: Bool) {
        native.choose(native: isNative)
    }

    // MARK: Offline

    private func installOfflineView() {
        offlineView.frame = rootView.bounds
        offlineView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        offlineView.isHidden = true
        offlineView.onRetry = { [weak self] in self?.retryFailedLoad() }
        rootView.addSubview(offlineView)

        // Called on the monitor's own queue.
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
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

    private func openExternally(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var presenter = rootView.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        diagnostics.log("opened external link (\(url.host ?? "-"))", script: "web")
        presenter.present(SFSafariViewController(url: url), animated: true)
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
    /// The handler's type must match WebKit's exactly. If it only nearly matches, this compiles but
    /// is never called.
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme != nil else {
            decisionHandler(.allow)
            return
        }
        let isTappedLink = navigationAction.navigationType == .linkActivated
            && navigationAction.targetFrame?.isMainFrame == true
        let decision = NavigationPolicy.decide(url, isTappedLink: isTappedLink, currentHost: webView.url?.host)
        decisionHandler(decision == .allow ? .allow : .cancel)
        follow(decision, request: navigationAction.request, url: url)
    }

    private func follow(_ decision: NavigationPolicy.Decision, request: URLRequest, url: URL) {
        switch decision {
        case .allow: break
        case let .cancel(reason):
            if let reason { diagnostics.log(reason, script: "web") }
        case .openExternally: openExternally(url)
        case .loadHere: webView.load(request)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        diagnostics.log("web content process terminated; reloading", script: "web", level: .warn)
        if native.ownsPlayback, UIApplication.shared.applicationState != .active {
            // Native has its own queue and plays on; loading the page now could interrupt it.
            isPageGone = true
            return
        }
        recoverPage()
    }

    private func recoverPage() {
        isPageGone = false
        if let event = native.pageLost() { recovery.note(event) }
        player.pageLost()
        recovery.recover(fallback: Self.startURL)
    }

    /// Another document, such as Google's sign-in: what was read from the old one is over.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        player.pageLost()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        diagnostics.notePageFinished(url: webView.url?.absoluteString)
        hasLoadedPage = true
        offlineView.isHidden = true
        failedURL = nil
        recovery.pageDidFinish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        diagnostics.log("navigation failed: \(error.localizedDescription)", script: "web", level: .error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Cancelled navigations (our own scheme/host cancellations) are not failures.
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        diagnostics.log("load failed: \(error.localizedDescription)", script: "web", level: .error)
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
        follow(NavigationPolicy.decidePopup(url), request: URLRequest(url: url), url: url)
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
        if case let .nativeCommand(action, time, fromBar) = bridgeMessage, message.frameInfo.isMainFrame {
            native.pageCommand(action, time: time, fromBar: fromBar)
        }
        if case let .playerSnapshot(snapshot) = bridgeMessage, message.frameInfo.isMainFrame {
            player.receive(snapshot)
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
