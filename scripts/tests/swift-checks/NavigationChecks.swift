import Foundation

func checkNavigation() {
    func tap(_ address: String, from host: String? = "music.youtube.com") -> NavigationPolicy.Decision {
        NavigationPolicy.decide(URL(string: address)!, isTappedLink: true, currentHost: host)
    }
    func redirect(_ address: String) -> NavigationPolicy.Decision {
        NavigationPolicy.decide(URL(string: address)!, isTappedLink: false, currentHost: "music.youtube.com")
    }
    func popup(_ address: String) -> NavigationPolicy.Decision { NavigationPolicy.decidePopup(URL(string: address)!) }
    func isRefused(_ decision: NavigationPolicy.Decision) -> Bool {
        if case .cancel(.some) = decision { return true }
        return false
    }

    expect(tap("https://music.youtube.com/watch?v=x") == .allow, "a link on the same host")
    expect(tap("https://www.youtube.com/watch?v=x") == .loadHere, "another YouTube host is loaded by the app")
    expect(tap("https://example.com/") == .openExternally, "a link that leaves YouTube")
    expect(tap("https://notyoutube.com/") == .openExternally, "a host that only looks like YouTube")
    expect(redirect("https://example.com/") == .allow, "redirects are left alone")
    expect(tap("blob:https://music.youtube.com/1") == .allow, "blob")

    for host in ["accounts.google.com", "accounts.google.co.uk", "accounts.google.de", "consent.google.com"] {
        expect(redirect("https://\(host)/signin") == .allow, "sign-in redirect \(host)")
        expect(popup("https://\(host)/signin") == .loadHere, "sign-in popup \(host)")
    }
    expect(tap("https://accounts.google.com.evil.com/") == .openExternally, "a fake sign-in host")

    for address in ["https://apps.apple.com/app/x", "https://play.google.com/store", "itms-apps://x",
                    "youtubemusic://x", "intent://x"] {
        expect(isRefused(tap(address)) && isRefused(redirect(address)) && isRefused(popup(address)), "refused \(address)")
    }
    expect(popup("about:blank") == .cancel(reason: nil), "an empty popup keeps the page")
    expect(popup("https://example.com/") == .openExternally, "a popup that leaves YouTube")
}
