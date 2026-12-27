import MediaPlayer
import UIKit

/// Lock-screen / Control Center remote commands for web playback.
///
/// The audible source is the YouTube Music web player's `<video>` element. This controller owns
/// the lock screen for it:
///   - relies on the single non-mixable playback category configured at launch (no lock-time
///     session upgrade/flip). It reads the page every 1 s while playing (5 s while paused) and
///     publishes to `MPNowPlayingInfoCenter` only when something changed;
///   - installs `MPRemoteCommandCenter` play/pause/toggle/seek/next/previous handlers and
///     forwards them to the injected scripts (`background.js`'s remotePause/Play/Toggle/Seek,
///     `music.js`'s remoteNext/remotePrev);
///   - loads artwork from YouTube Music's current artwork URL for the lock screen.
///
/// `BackgroundPlaybackKeeper` installs this when the app leaves the foreground with a track
/// loaded, playing or paused, and uninstalls it on returning. While `NativePlayback` has the
/// sound it installs its own controls instead.
@MainActor
final class WebFallbackRemoteControl {
    private let page: PagePlayer
    private let diagnostics: DiagnosticsStore

    private lazy var targets = RemoteCommandTargets(.init(
        play: { [weak self] in self?.send(.remotePlay, label: "play") },
        pause: { [weak self] in self?.send(.remotePause, label: "pause") },
        toggle: { [weak self] in self?.send(.remoteToggle, label: "toggle") },
        seek: { [weak self] in self?.send(.remoteSeek($0), label: "seek(\(String(format: "%.1f", $0)))") },
        next: { [weak self] in self?.send(.next, label: "next") },
        previous: { [weak self] in self?.send(.previous, label: "previous") }
    ))
    private var refreshTask: Task<Void, Never>?
    private var active = false
    private var nowPlayingPublished = false
    private var nowPlayingLoggedKey: String?

    /// What the system was last told, to publish only real changes.
    private var published: (signature: String, elapsed: Double, rate: Double, at: Date)?
    private var trackKey: String?
    private var safetyCheckAt = Date.distantPast
    private var pollInterval: Duration = .seconds(1)

    private var artwork: MPMediaItemArtwork?
    private var artworkKey: String?
    private var artworkAttempts = 0
    private var artworkRetryAt: Date?
    private var artworkTask: Task<Void, Never>?

    /// Keeps the app alive across a slow track change while locked.
    private lazy var trackGuard = TrackAdvanceGuard(
        play: { [weak self] in self?.send(.remotePlay, label: "guard play") },
        next: { [weak self] in self?.send(.next, label: "guard next") },
        log: { [weak self] in self?.log($0) }
    )

    init(
        page: PagePlayer,
        diagnostics: DiagnosticsStore
    ) {
        self.page = page
        self.diagnostics = diagnostics
    }

    /// Called when the app leaves the foreground with web playback in control.
    func install() {
        guard !active else { return }
        active = true
        targets.install()
        // The session category was fixed non-mixable at launch; do NOT re-categorize or
        // re-activate here — touching an active WebKit session during the lock transition
        // interrupts its audio and causes the audible pause.
        let exclusiveOK = PlaybackAudioSession.categoryIsExclusive
        safetyCheckAt = Date()
        log("remote-control: installed (web fallback) exclusive=\(exclusiveOK ? 1 : 0) " +
            "session=\(PlaybackAudioSession.statusText())",
            level: exclusiveOK ? .info : .warn)
        startRefresh()
    }

    /// Called on returning to the foreground: drop our targets, clear Now Playing and stop
    /// refreshing. Restoring the foreground session is done by BackgroundPlaybackKeeper.
    func uninstall() {
        guard active else { return }
        active = false
        refreshTask?.cancel()
        refreshTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        targets.remove()
        clearNowPlaying()
        trackGuard.reset()
        trackKey = nil
        clearArtwork()
        log("remote-control: removed")
    }

    /// Publishes now, then keeps polling.
    private func startRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.active else { return }
                // Only restore the stable category if it actually drifted, and only take the
                // session back if music is meant to be on. Otherwise leave it untouched.
                if !PlaybackAudioSession.categoryIsExclusive {
                    PlaybackAudioSession.reapplyCategory()
                    if self.published?.rate ?? 0 > 0 {
                        let ok = PlaybackAudioSession.activate()
                        self.log("remote-control: playback session restored after drift ok=\(ok ? 1 : 0) " +
                            "session=\(PlaybackAudioSession.statusText())", level: ok ? .info : .warn)
                    }
                }
                await self.publishNowPlayingNow()
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
            }
        }
    }

    private func refreshTargets() {
        guard active else { return }
        targets.refresh()
        safetyCheckAt = Date()
    }

    // MARK: Now Playing info from the web player

    private func publishNowPlayingNow() async {
        guard active else { return }
        guard let snap = await page.decode(WebNowPlaying.self, from: .nowPlaying) else { return }
        guard active else { return }

        pollInterval = .seconds(snap.playing || snap.intent ? 1 : 5)
        trackGuard.update(.init(
            intent: snap.intent, playing: snap.playing, buffering: snap.buffering, ended: snap.ended,
            endOfQueue: snap.endOfQueue, videoId: snap.videoId, elapsed: snap.elapsed, duration: snap.duration
        ))

        let now = Date()
        let track = snap.videoId.isEmpty ? "\(snap.title)|\(snap.artist)" : snap.videoId
        let trackChanged = track != trackKey
        trackKey = track
        let safetyDue = now.timeIntervalSince(safetyCheckAt) >= 10
        if trackChanged || safetyDue { refreshTargets() }
        updateArtwork(track: track, url: snap.artwork, now: now)

        let rate = snap.playing ? snap.rate : 0
        let signature = "\(track)|\(snap.title)|\(snap.artist)|\(snap.playing)|\(snap.rate)|" +
            "\(Int(snap.duration.rounded()))|\(artwork != nil)"
        if let last = published, last.signature == signature, !safetyDue,
           abs(snap.elapsed - (last.elapsed + now.timeIntervalSince(last.at) * last.rate)) <= 1.5 {
            return
        }
        published = (signature, snap.elapsed, rate, now)

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snap.title.isEmpty ? "Onlymusic" : snap.title,
            MPMediaItemPropertyPlaybackDuration: snap.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snap.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: snap.playing ? snap.rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: snap.rate
        ]
        if !snap.artist.isEmpty {
            info[MPMediaItemPropertyArtist] = snap.artist
        }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = snap.playing ? .playing : .paused
        nowPlayingPublished = true

        let key = "\(snap.playing ? 1 : 0)|\(snap.title)|\(snap.artist)|\(String(format: "%.2f", snap.rate))|\(artwork != nil ? 1 : 0)"
        if nowPlayingLoggedKey != key {
            nowPlayingLoggedKey = key
            log("now playing: published title=\"\(String(snap.title.prefix(48)))\" " +
                "artist=\"\(String(snap.artist.prefix(32)))\" state=\(snap.playing ? "playing" : "paused") " +
                "duration=\(String(format: "%.1f", snap.duration)) elapsed=\(String(format: "%.2f", snap.elapsed)) " +
                "rate=\(String(format: "%.2f", snap.rate)) artwork=\(artwork != nil ? 1 : 0) " +
                "session=\(PlaybackAudioSession.statusText())")
        }
    }

    private func clearArtwork() {
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkKey = nil
        artworkAttempts = 0
        artworkRetryAt = nil
    }

    /// Artwork belongs to one track: cleared when it changes, retried up to 3 times.
    private func updateArtwork(track: String, url: String, now: Date) {
        let key = "\(track)|\(url)"
        if key != artworkKey {
            clearArtwork()
            artworkKey = key
            loadArtwork(from: url, key: key)
        } else if let retryAt = artworkRetryAt, now >= retryAt {
            artworkRetryAt = nil
            loadArtwork(from: url, key: key)
        }
    }

    private func loadArtwork(from urlString: String, key: String) {
        guard let url = URL(string: urlString), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return
        }
        artworkAttempts += 1
        artworkTask = Task { @MainActor [weak self] in
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let self, !Task.isCancelled, self.active, self.artworkKey == key else { return }
                guard let image = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.log("artwork: loaded (\(Int(image.size.width))x\(Int(image.size.height)))")
                await self.publishNowPlayingNow()
            } catch {
                guard let self, !Task.isCancelled, self.artworkKey == key else { return }
                if self.artworkAttempts <= 3 {
                    self.artworkRetryAt = Date().addingTimeInterval(Double(self.artworkAttempts) * 2)
                }
                self.log("artwork: load failed (\(error.localizedDescription))", level: .warn)
            }
        }
    }

    private func clearNowPlaying() {
        guard nowPlayingPublished else { return }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        nowPlayingPublished = false
        nowPlayingLoggedKey = nil
        published = nil
        log("now playing: cleared (web fallback)")
    }

    // MARK: Remote command handlers

    private func send(_ call: PageCall, label: String) {
        guard active else { return }
        log("remote-control: \(label) received (web fallback)")
        Task { [weak self] in
            guard let self else { return }
            do {
                let handled = try await self.page.run(call)
                self.log("remote-control: \(label) -> \(handled ? "handled" : "not handled")")
                guard handled else { return }
                // Give the page a moment to update its media element, then publish again and pick
                // up the new poll rate.
                try? await Task.sleep(for: .milliseconds(150))
                if self.active { self.startRefresh() }
            } catch {
                self.log("remote-control: \(label) JS failed: \(error.localizedDescription)")
            }
        }
    }

    private func log(_ message: String, level: LogLevel = .info) {
        diagnostics.log(String(message.prefix(480)), script: "background", level: level)
    }
}
