import MediaPlayer
import UIKit
import WebKit

/// Lock-screen / Control Center remote commands for web playback.
///
/// The audible source is the YouTube Music web player's `<video>` element. The bare mixable
/// background session does not install `MPRemoteCommandCenter` handlers and is not eligible to
/// own Now Playing, so a lock-screen press would be lost. This controller owns the lock screen
/// for that path:
///   - relies on the single non-mixable playback category configured at launch (no lock-time
///     session upgrade/flip). It reads the page every 1 s while playing (5 s while paused) and
///     publishes to `MPNowPlayingInfoCenter` only when something changed;
///   - installs `MPRemoteCommandCenter` play/pause/toggle/seek/next/previous handlers and
///     forwards them to the injected scripts (`background.js`'s remotePause/Play/Toggle/Seek,
///     `music.js`'s remoteNext/remotePrev);
///   - loads artwork from YouTube Music's current artwork URL for the lock screen.
///
/// `BackgroundPlaybackKeeper` installs this when the app leaves the foreground with a track
/// loaded, playing or paused, and uninstalls it on returning. A future native AVPlayer owner should
/// take over these commands (this controller is the web-fallback owner).
@MainActor
final class WebFallbackRemoteControl {
    private static let pauseJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.remotePause && window.__onlymusicBg.remotePause());}catch(e){return false;}})()"
    private static let playJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.remotePlay && window.__onlymusicBg.remotePlay());}catch(e){return false;}})()"
    private static let toggleJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.remoteToggle && window.__onlymusicBg.remoteToggle());}catch(e){return false;}})()"
    private static let nextJS = "(function(){try{window.__onlymusicBg&&window.__onlymusicBg.remoteSkip&&window.__onlymusicBg.remoteSkip();return !!(window.__onlymusic && window.__onlymusic.remoteNext && window.__onlymusic.remoteNext());}catch(e){return false;}})()"
    private static let previousJS = "(function(){try{window.__onlymusicBg&&window.__onlymusicBg.remoteSkip&&window.__onlymusicBg.remoteSkip();return !!(window.__onlymusic && window.__onlymusic.remotePrevious && window.__onlymusic.remotePrevious());}catch(e){return false;}})()"

    /// Reads title/artist/artwork and the playback clock. Prefers YouTube Music's `playerApi`
    /// (`ytmusic-player.playerApi`, falling back to `#movie_player`), then the player bar DOM,
    /// then `document.title` and `navigator.mediaSession.metadata`.
    private static let nowPlayingJS = """
    (function(){try{
      var api=null;
      try{var el=document.querySelector('ytmusic-player');if(el&&el.playerApi)api=el.playerApi;}catch(e){}
      if(!api){try{var mp=document.querySelector('#movie_player');if(mp&&typeof mp.getCurrentTime==='function')api=mp;}catch(e){}}
      var v=document.querySelector('video.html5-main-video')||document.querySelector('video');
      var ms=(navigator.mediaSession&&navigator.mediaSession.metadata)||null;
      var title=(ms&&ms.title)||'';
      var artist=(ms&&ms.artist)||'';
      var artwork='';
      try{if(ms&&ms.artwork&&ms.artwork.length){artwork=ms.artwork[ms.artwork.length-1].src||'';}}catch(e){}
      var duration=(v&&isFinite(v.duration))?Number(v.duration):0;
      var elapsed=(v&&isFinite(v.currentTime))?Number(v.currentTime):0;
      var playing=!!(v&&!v.paused&&!v.ended);
      var rate=(v&&isFinite(v.playbackRate))?Number(v.playbackRate):1;
      if(api){
        try{var d=api.getVideoData&&api.getVideoData();if(d){if(!title)title=d.title||'';if(!artist)artist=d.author||'';}}catch(e){}
        try{if(typeof api.getDuration==='function'){var dd=Number(api.getDuration());if(isFinite(dd)&&dd>0)duration=dd;}}catch(e){}
        try{if(typeof api.getCurrentTime==='function'){var ct=Number(api.getCurrentTime());if(isFinite(ct))elapsed=ct;}}catch(e){}
        try{if(typeof api.getPlayerState==='function'){var ps=Number(api.getPlayerState());if(ps===1)playing=true;else if(ps===2||ps===0)playing=false;}}catch(e){}
      }
      if(!title||!artist){
        var bar=document.querySelector('ytmusic-player-bar, ytmusic-player');
        if(bar){try{
          if(!title){var te=bar.querySelector('.title, .song-title, [slot="title"], .content-info-wrapper .title');if(te)title=(te.textContent||'').trim();}
          if(!artist){var ae=bar.querySelector('.subtitle, .byline, .artist, [slot="byline"], .content-info-wrapper .subtitle');if(ae)artist=(ae.textContent||'').trim();}
        }catch(e){}}
      }
      var videoId='',buffering=!!(v&&v.readyState<3),ended=!!(v&&v.ended),endOfQueue=false,intent=false;
      if(api){
        try{var vd=api.getVideoData&&api.getVideoData();if(vd)videoId=vd.video_id||vd.videoId||'';}catch(e){}
        try{var st=Number(api.getPlayerState&&api.getPlayerState());if(st===3)buffering=true;if(st===0)ended=true;}catch(e){}
      }
      try{var q=document.querySelectorAll('ytmusic-player-queue-item');endOfQueue=q.length>0&&q[q.length-1].hasAttribute('selected');}catch(e){}
      try{var bg=window.__onlymusicBg;intent=!!(bg&&bg.shouldBePlaying&&bg.shouldBePlaying());}catch(e){}
      if(!title){title=(document.title||'').replace(/\\s*-\\s*YouTube Music\\s*$/,'');}
      return JSON.stringify({title:String(title),artist:String(artist),artwork:String(artwork),duration:duration,elapsed:elapsed,playing:playing,rate:rate,videoId:String(videoId),buffering:buffering,ended:ended,endOfQueue:endOfQueue,intent:intent});
    }catch(e){return '';}})()
    """

    private let webViewProvider: () -> WKWebView?
    private let diagnostics: DiagnosticsStore

    private var remoteCommandTokens: [(MPRemoteCommand, Any)] = []
    private var refreshTask: Task<Void, Never>?
    private var active = false
    private var nowPlayingPublished = false
    private var nowPlayingLoggedKey: String?
    private var lastExclusiveOK: Bool?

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
        play: { [weak self] in self?.evaluateRemote(Self.playJS, label: "guard play") },
        next: { [weak self] in self?.evaluateRemote(Self.nextJS, label: "guard next") },
        log: { [weak self] in self?.log($0) }
    )

    init(
        webViewProvider: @escaping () -> WKWebView?,
        diagnostics: DiagnosticsStore
    ) {
        self.webViewProvider = webViewProvider
        self.diagnostics = diagnostics
    }

    var isActive: Bool { active }

    /// Called when the app leaves the foreground with web playback in control.
    func install() {
        guard !active else { return }
        active = true
        installTargets()
        // The session category was fixed non-mixable at launch; do NOT re-categorize or
        // re-activate here — touching an active WebKit session during the lock transition
        // interrupts its audio and causes the audible pause.
        let exclusiveOK = PlaybackAudioSession.categoryIsExclusive
        lastExclusiveOK = exclusiveOK
        safetyCheckAt = Date()
        log("remote-control: installed (web fallback) exclusive=\(exclusiveOK ? 1 : 0) " +
            "session=\(PlaybackAudioSession.statusText())",
            level: exclusiveOK ? "info" : "warn")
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
        removeTargets()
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
                        self.lastExclusiveOK = ok
                        self.log("remote-control: playback session restored after drift ok=\(ok ? 1 : 0) " +
                            "session=\(PlaybackAudioSession.statusText())", level: ok ? "info" : "warn")
                    }
                }
                await self.publishNowPlayingNow()
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
            }
        }
    }

    /// WKWebView can wipe remote-command targets when its media state changes. New targets are
    /// added before the old ones are removed so there is never a gap.
    private func refreshTargets() {
        guard active else { return }
        let old = remoteCommandTokens
        remoteCommandTokens = []
        installTargets()
        for (command, token) in old { command.removeTarget(token) }
        safetyCheckAt = Date()
    }

    private func installTargets() {
        guard remoteCommandTokens.isEmpty else { return }
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true

        let playToken = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePlay() }
            return self == nil ? .commandFailed : .success
        }
        let pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePause() }
            return self == nil ? .commandFailed : .success
        }
        let toggleToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemoteToggle() }
            return self == nil ? .commandFailed : .success
        }
        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let seek = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = seek.positionTime
            Task { @MainActor in self?.handleRemoteSeek(to: position) }
            return self == nil ? .commandFailed : .success
        }
        let nextToken = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemoteNext() }
            return self == nil ? .commandFailed : .success
        }
        let previousToken = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePrevious() }
            return self == nil ? .commandFailed : .success
        }
        remoteCommandTokens = [
            (center.playCommand, playToken),
            (center.pauseCommand, pauseToken),
            (center.togglePlayPauseCommand, toggleToken),
            (center.changePlaybackPositionCommand, seekToken),
            (center.nextTrackCommand, nextToken),
            (center.previousTrackCommand, previousToken)
        ]
    }

    private func removeTargets() {
        for (command, token) in remoteCommandTokens {
            command.removeTarget(token)
        }
        remoteCommandTokens.removeAll()
    }

    // MARK: Now Playing info from the web player

    private struct NowPlayingSnapshot {
        let title: String
        let artist: String
        let artworkURL: String
        let duration: Double
        let elapsed: Double
        let rate: Double
        let playing: Bool
        let videoId: String
        let buffering: Bool
        let ended: Bool
        let endOfQueue: Bool
        /// background.js says background audio is meant to be running.
        let intent: Bool
    }

    private func queryNowPlaying() async -> NowPlayingSnapshot? {
        guard let webView = webViewProvider() else { return nil }
        do {
            let value = try await webView.evaluateJavaScript(Self.nowPlayingJS)
            guard let json = value as? String, let data = json.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            let title = obj["title"] as? String ?? ""
            let artist = obj["artist"] as? String ?? ""
            let artworkURL = obj["artwork"] as? String ?? ""
            let duration = (obj["duration"] as? NSNumber)?.doubleValue ?? 0
            let elapsed = (obj["elapsed"] as? NSNumber)?.doubleValue ?? 0
            let rate = (obj["rate"] as? NSNumber)?.doubleValue ?? 1
            let playing = (obj["playing"] as? NSNumber)?.boolValue ?? (obj["playing"] as? Bool ?? false)
            return NowPlayingSnapshot(
                title: title,
                artist: artist,
                artworkURL: artworkURL,
                duration: duration.isFinite ? max(0, duration) : 0,
                elapsed: elapsed.isFinite ? max(0, elapsed) : 0,
                rate: rate.isFinite && rate > 0 ? rate : 1,
                playing: playing,
                videoId: obj["videoId"] as? String ?? "",
                buffering: (obj["buffering"] as? NSNumber)?.boolValue ?? false,
                ended: (obj["ended"] as? NSNumber)?.boolValue ?? false,
                endOfQueue: (obj["endOfQueue"] as? NSNumber)?.boolValue ?? false,
                intent: (obj["intent"] as? NSNumber)?.boolValue ?? false
            )
        } catch {
            return nil
        }
    }

    private func publishNowPlayingNow() async {
        guard active else { return }
        guard let snap = await queryNowPlaying() else { return }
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
        updateArtwork(track: track, url: snap.artworkURL, now: now)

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
                self.log("artwork: load failed (\(error.localizedDescription))", level: "warn")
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

    private func handleRemotePlay() { evaluateRemote(Self.playJS, label: "play") }
    private func handleRemotePause() { evaluateRemote(Self.pauseJS, label: "pause") }
    private func handleRemoteToggle() { evaluateRemote(Self.toggleJS, label: "toggle") }
    private func handleRemoteNext() { evaluateRemote(Self.nextJS, label: "next") }
    private func handleRemotePrevious() { evaluateRemote(Self.previousJS, label: "previous") }

    private func handleRemoteSeek(to position: Double) {
        let t = position.isFinite ? max(0, position) : 0
        let js = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.remoteSeek && window.__onlymusicBg.remoteSeek(\(t)));}catch(e){return false;}})()"
        evaluateRemote(js, label: "seek(\(String(format: "%.1f", t)))")
    }

    private func evaluateRemote(_ script: String, label: String) {
        guard active else { return }
        log("remote-control: \(label) received (web fallback)")
        Task { [weak self] in
            guard let self else { return }
            guard let webView = self.webViewProvider() else {
                self.log("remote-control: \(label) failed (no web view)")
                return
            }
            do {
                let value = try await webView.evaluateJavaScript(script)
                let handled = (value as? NSNumber)?.boolValue ?? (value as? Bool ?? false)
                self.log("remote-control: \(label) -> \(handled ? "handled" : "not handled")")
                if handled {
                    // Give the page a moment to update its media element, then refresh Now Playing.
                    try? await Task.sleep(for: .milliseconds(150))
                    // Publish again and pick up the new poll rate.
                    if self.active { self.startRefresh() }
                }
            } catch {
                self.log("remote-control: \(label) JS failed: \(error.localizedDescription)")
            }
        }
    }

    private func log(_ message: String, level: String = "info") {
        diagnostics.appendLog(script: "background", level: level, message: String(message.prefix(480)))
        Log.log(script: "background", level: level, message: message)
    }
}
