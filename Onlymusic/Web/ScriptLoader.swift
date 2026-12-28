import Foundation
import WebKit

/// Loads the bundled injected scripts as WKUserScripts in a fixed order.
/// Spec: docs/USERSCRIPTS.md. Order and injection times: docs/ARCHITECTURE.md §4.
struct ScriptLoader {
    struct Module {
        let name: String
        let injectionTime: WKUserScriptInjectionTime
        let forMainFrameOnly: Bool
    }

    /// Order matters: adblock, background and music hooks must be installed before the page's
    /// own scripts run. Scripts are injected into the page world (WKUserScript default) so they
    /// can patch the page's `fetch`, `JSON`, `ytInitialPlayerResponse` and `document`.
    static let modules: [Module] = [
        Module(name: "adblock", injectionTime: .atDocumentStart, forMainFrameOnly: false),
        Module(name: "background", injectionTime: .atDocumentStart, forMainFrameOnly: false),
        // YouTube Music specific hooks: "Are you there?" auto-continue, `_lact` heartbeat,
        // playerApi transport for lock-screen next/previous. Top frame only.
        Module(name: "music", injectionTime: .atDocumentStart, forMainFrameOnly: true),
        // The queue, menus and settings for the native player. Top frame only.
        Module(name: "player", injectionTime: .atDocumentStart, forMainFrameOnly: true),
        // DOM/CSS cleanup (promo banners, "Open in app" links). Runs after the page is parsed.
        Module(name: "ui-cleanup", injectionTime: .atDocumentEnd, forMainFrameOnly: false),
    ]

    func makeUserScripts() -> [WKUserScript] {
        Self.modules.compactMap { module in
            guard let source = Self.source(named: module.name) else {
                NSLog("[Onlymusic] script resource missing: \(module.name).js")
                return nil
            }
            return WKUserScript(
                source: source,
                injectionTime: module.injectionTime,
                forMainFrameOnly: module.forMainFrameOnly
            )
        }
    }

    private static func source(named name: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
