import Foundation
import WebKit

/// Factory for the single web-view configuration used by Onlymusic.
///
/// These settings are fixed decisions (docs/ARCHITECTURE.md §3). The important ones for
/// YouTube Music are:
///  - `.default()` data store: keeps the Google sign-in, library and history across launches;
///  - default Safari-like user agent: Google refuses sign-in from web views that identify
///    themselves as embedded apps, so no `applicationNameForUserAgent`;
///  - `mediaTypesRequiringUserActionForPlayback = []`: scripts must be able to call `play()`
///    without a user gesture (autoplay, background resume, lock-screen remote play).
///
/// Unlike Onlyu there is no hardware-decode policy here: Onlymusic is audio-first and does
/// not touch WebKit's private codec configuration.
enum WebViewConfigurationBuilder {
    /// Name of the JS ⇄ Swift message channel (docs/ARCHITECTURE.md §5).
    static let bridgeName = "onlymusic"

    static func makeConfiguration(scriptLoader: ScriptLoader) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()

        // Persistent cookies and storage: keeps the Google sign-in across launches.
        configuration.websiteDataStore = .default()

        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        // Scripts must be able to call play() without a user gesture (autoplay, background resume).
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Music videos in YouTube Music can use the system picture-in-picture player.
        configuration.allowsPictureInPictureMediaPlayback = true

        // Deliberately no `applicationNameForUserAgent`: Google refuses sign-in from
        // web views that identify themselves as embedded apps.

        for script in scriptLoader.makeUserScripts() {
            configuration.userContentController.addUserScript(script)
        }

        return configuration
    }
}
