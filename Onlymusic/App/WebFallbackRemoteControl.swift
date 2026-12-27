import Foundation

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

    private lazy var lockScreen = LockScreenControls(.init(
        play: { [weak self] in self?.send(.remotePlay, label: "play") },
        pause: { [weak self] in self?.send(.remotePause, label: "pause") },
        toggle: { [weak self] in self?.send(.remoteToggle, label: "toggle") },
        seek: { [weak self] in self?.send(.remoteSeek($0), label: "seek(\(String(format: "%.1f", $0)))") },
        next: { [weak self] in self?.send(.next, label: "next") },
        previous: { [weak self] in self?.send(.previous, label: "previous") }
    ), log: { [weak self] in self?.log($0, level: $1) })
    private var refreshTask: Task<Void, Never>?
    private var active = false
    private var trackKey: String?
    private var safetyCheckAt = Date.distantPast
    private var pollInterval: Duration = .seconds(1)

    /// Keeps the app alive across a slow track change while locked.
    private var trackGuard = TrackAdvanceGuard()
    private let awake = BackgroundTaskHold("Onlymusic.NextTrack")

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
        lockScreen.install()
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
        lockScreen.remove()
        trackGuard = TrackAdvanceGuard()
        awake.end()
        trackKey = nil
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
                    if self.lockScreen.showsPlaying {
                        let ok = PlaybackAudioSession.activate()
                        self.log("remote-control: playback session restored after drift ok=\(ok ? 1 : 0) " +
                            "session=\(PlaybackAudioSession.statusText())", level: ok ? .info : .warn)
                    }
                }
                await self.publishNowPlaying()
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
            }
        }
    }

    private func publishNowPlaying() async {
        guard active else { return }
        guard let snap = await page.decode(WebNowPlaying.self, from: .nowPlaying) else { return }
        guard active else { return }

        pollInterval = .seconds(snap.playing || snap.intent ? 1 : 5)
        guardTrackChange(snap)

        let track = snap.videoId.isEmpty ? "\(snap.title)|\(snap.artist)" : snap.videoId
        let safetyDue = Date().timeIntervalSince(safetyCheckAt) >= 10
        if track != trackKey || safetyDue {
            lockScreen.reassertButtons()
            safetyCheckAt = Date()
        }
        trackKey = track
        lockScreen.setArtwork(snap.artwork, track: track)
        let info = LockScreenControls.NowPlaying(
            track: track, title: snap.title, artist: snap.artist, duration: snap.duration, elapsed: snap.elapsed,
            rate: snap.playing ? snap.rate : 0, defaultRate: snap.rate, isPlaying: snap.playing
        )
        if safetyDue { lockScreen.publish(info) } else { lockScreen.update(info) }
    }

    private func guardTrackChange(_ snap: WebNowPlaying) {
        let decision = trackGuard.update(snap, at: Date())
        if decision.stayAwake { awake.begin() } else { awake.end() }
        switch decision.action {
        case .none: break
        case .play:
            log("track guard: stuck, play()")
            send(.remotePlay, label: "guard play")
        case .next:
            log("track guard: stuck, next()")
            send(.next, label: "guard next")
        case .giveUp: log("track guard: still stuck, giving up")
        }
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
