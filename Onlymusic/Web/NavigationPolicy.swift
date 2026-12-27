import Foundation

/// Where a link may go (docs/ARCHITECTURE.md §3). No WebKit, so `scripts/tests/swift-checks` runs
/// it on the Mac.
nonisolated enum NavigationPolicy {
    enum Decision: Equatable {
        /// Let the web view carry on.
        case allow
        /// `reason` is for the log; `nil` isn't worth a line.
        case cancel(reason: String?)
        /// Show it over the app.
        case openExternally
        /// Cancel it and load the address in the main web view.
        case loadHere
    }

    private static let allowedSchemes: Set<String> = ["http", "https", "about", "blob", "data"]
    /// "Get the app" links promoted on the mobile page.
    private static let storeHosts = ["apps.apple.com", "itunes.apple.com", "play.google.com"]
    private static let youTubeHosts = ["youtube.com", "youtu.be", "youtube-nocookie.com"]

    /// `isTappedLink`: a link tapped in the main frame. Only those are redirected: sign-in
    /// redirects and form posts stay untouched.
    static func decide(_ url: URL, isTappedLink: Bool, currentHost: String?) -> Decision {
        if let refusal = refusal(url) { return refusal }
        guard isTappedLink, isWeb(url) else { return .allow }
        if !isInternal(url) { return .openExternally }
        // Loading it ourselves stops iOS handing the tap to the native app.
        return url.host == currentHost ? .allow : .loadHere
    }

    /// `target="_blank"` and `window.open`. There is only one web view, so sign-in and other
    /// internal popups open in it.
    static func decidePopup(_ url: URL) -> Decision {
        if let refusal = refusal(url) { return refusal }
        // Some popups open about:blank first: it would replace the page with an empty one.
        if url.scheme?.lowercased() == "about" { return .cancel(reason: nil) }
        return isInternal(url) ? .loadHere : .openExternally
    }

    private static func refusal(_ url: URL) -> Decision? {
        // Never hand off to the native YouTube Music app, Google Chrome or another app's scheme.
        let scheme = url.scheme?.lowercased() ?? ""
        guard allowedSchemes.contains(scheme) else { return .cancel(reason: "cancelled \(scheme) navigation") }
        if let host = url.host?.lowercased(), matches(host, storeHosts) {
            return .cancel(reason: "blocked external host \(host)")
        }
        return nil
    }

    private static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// YouTube and Google sign-in / consent hosts stay in the web view.
    private static func isInternal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return true }
        if matches(host, youTubeHosts) { return true }
        // accounts.google.com plus the country domains sign-in bounces through.
        return host.range(of: #"^(accounts|consent|myaccount|gds)\.google\.[a-z]{2,3}(\.[a-z]{2})?$"#,
                          options: .regularExpression) != nil
    }

    private static func matches(_ host: String, _ hosts: [String]) -> Bool {
        hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
