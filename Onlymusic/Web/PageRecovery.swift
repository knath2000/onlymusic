import WebKit

/// Restores the track and position after iOS kills the web content process.
/// Music resumes only if it was playing; if iOS refuses, the page is left showing "paused".
@MainActor
final class PageRecovery {
    private struct Playback {
        var videoId: String
        var time: Double
        var playing: Bool
    }

    private weak var webView: WKWebView?
    private let diagnostics: DiagnosticsStore
    private let onRestored: () -> Void
    private var last: Playback?
    private var pending: Playback?
    private var task: Task<Void, Never>?

    init(webView: WKWebView, diagnostics: DiagnosticsStore, onRestored: @escaping () -> Void) {
        self.webView = webView
        self.diagnostics = diagnostics
        self.onRestored = onRestored
    }

    func note(_ event: PlayerEvent) {
        // The reloading page reports zeros; keep what was saved until restoring is done.
        guard pending == nil, let videoId = event.videoId, !videoId.isEmpty else { return }
        last = Playback(videoId: videoId, time: event.currentTime ?? 0, playing: event.playing)
    }

    func recover(fallback: URL) {
        task?.cancel()
        guard let webView else { return }
        var target = webView.url ?? fallback
        pending = last
        if let pending, var components = URLComponents(string: "https://music.youtube.com/watch") {
            let list = URLComponents(url: target, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "list" }
            components.queryItems = [URLQueryItem(name: "v", value: pending.videoId)] + (list.map { [$0] } ?? [])
            target = components.url ?? target
        }
        webView.load(URLRequest(url: target))
    }

    func pageDidFinish() {
        guard let playback = pending else { return }
        task?.cancel()
        task = Task { [weak self] in
            await self?.restore(playback)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.onRestored()
        }
    }

    private func restore(_ playback: Playback) async {
        // Only ids made of URL-safe characters are spliced into the script.
        guard playback.videoId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return }
        let seek = "(function(){try{var m=window.__onlymusic;if(!m||m.getState().videoId!=='\(playback.videoId)')return false;" +
            "m.seek(\(max(0, playback.time)));\(playback.playing ? "m.play()" : "m.pause()");return true;}catch(e){return false;}})()"
        var restored = false
        for _ in 0..<30 {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if await evaluate(seek) {
                restored = true
                break
            }
        }
        diagnostics.appendLog(script: "web", level: "info", message: "page recovery: restored=\(restored ? 1 : 0)")
        guard restored else { return }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        if !playback.playing {
            // The reloaded page may autoplay after the first pause.
            _ = await evaluate("(function(){try{return !!window.__onlymusic.pause();}catch(e){return false;}})()")
        } else if await evaluate("(function(){try{return !window.__onlymusicBg.isPlaying();}catch(e){return false;}})()") {
            // Blocked (e.g. background autoplay): show paused rather than falsely playing.
            _ = await evaluate("(function(){try{return !!window.__onlymusicBg.remotePause();}catch(e){return false;}})()")
        }
    }

    private func evaluate(_ script: String) async -> Bool {
        guard let webView else { return false }
        let value = try? await webView.evaluateJavaScript(script)
        return (value as? NSNumber)?.boolValue ?? false
    }
}
