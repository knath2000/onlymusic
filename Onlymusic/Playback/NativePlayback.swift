import AVFoundation
import MediaPlayer
import UIKit
import WebKit

/// Plays one track through AVPlayer when asked to from the diagnostics sheet (docs/NATIVE_AUDIO.md,
/// N1). The web player stays the default: it keeps playing until the native stream is ready, and
/// takes over again at the same position on any failure, at the end of the track, on next/previous
/// and when it is played in the page.
@MainActor
final class NativePlayback {
    private enum State { case idle, loading, active }

    /// How the web player carries on.
    private enum Return {
        /// At native's position, playing or paused as native was.
        case resume
        /// As the page is: it has already started by itself.
        case pagePosition
        case skip(forward: Bool)
    }

    /// Request, playlist and stream together.
    private static let startLimit = 14.0
    private static let stuckLimit = 10.0
    /// How long the page may take to have a position worth handing over.
    private static let settleLimit = 5.0

    /// Called after the web player got the sound back.
    var onRelease: (() -> Void)?

    private let webView: WKWebView
    private let diagnostics: DiagnosticsStore
    private var state = State.idle { didSet { showState() } }
    /// Bumped whenever a start or a track is over; async work from an older one stops.
    private var serial = 0

    private var videoId = ""
    private var title = ""
    private var artist = ""
    private var artwork: MPMediaItemArtwork?
    private var player: AVPlayer?

    private var observers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    private var controlObservation: NSKeyValueObservation?
    private var tickTask: Task<Void, Never>?
    private var pausedAt = Date.distantPast
    private var resumeAfterInterruption = false
    /// WebKit takes the lock screen back while its page pauses and while the app is being left.
    private var contestedUntil = Date.distantPast
    private var lastCommand: (source: NativeButton.Source, at: Date)?
    /// What the user last asked for, whatever the system has done to the player since.
    private var wantsPlaying = false
    private var interruptionActive = false
    private var interruptedAt = Date.distantPast
    /// When native last took the sound from the page.
    private var tookSoundAt = Date.distantPast
    /// When the page last got the sound back; WebKit then interrupts the app's own session.
    private(set) var releasedAt = Date.distantPast
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private lazy var remote = RemoteCommandTargets(.init(
        play: { [weak self] in self?.command("play", from: .app) },
        pause: { [weak self] in self?.command("pause", from: .app) },
        toggle: { [weak self] in self?.command("toggle", from: .app) },
        seek: { [weak self] in self?.command("seekto", time: $0, from: .app) },
        next: { [weak self] in self?.command("nexttrack", from: .app) },
        previous: { [weak self] in self?.command("previoustrack", from: .app) }
    ))

    init(webView: WKWebView, diagnostics: DiagnosticsStore) {
        self.webView = webView
        self.diagnostics = diagnostics
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Taking over while the app is being left would touch the session during the lock.
                guard let self else { return }
                if self.state == .loading { self.cancelLoading("The app was left before the stream was ready.") }
                self.contestedUntil = Date().addingTimeInterval(8)
                self.reclaimControls()
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// True while native owns the sound, playing or paused.
    var ownsPlayback: Bool { state == .active }

    // MARK: Start

    /// `page` is the loaded track. One stream request, no retries.
    func start(page: StreamProbe.Page, title: String, artist: String, vpn: Bool) async {
        guard state == .idle else { return }
        serial += 1
        let serial = serial
        state = .loading
        diagnostics.nativeNote = nil
        videoId = page.videoId
        self.title = title
        self.artist = artist
        let started = Date()

        let (app, address) = await StreamProbe.fetch(videoId: page.videoId)
        diagnostics.addStreamProbe(.init(title: title, vpn: vpn, page: page, app: app))
        guard serial == self.serial else { return }
        if forces("start") { return cancelLoading("Forced for testing.") }
        guard app.outcome == .ok else { return cancelLoading("YouTube refused the stream (\(app.outcome.rawValue)).") }
        guard !app.ads else { return cancelLoading("The stream came with ads.") }
        guard let address else { return cancelLoading("There is no separate audio stream.") }

        let item = AVPlayerItem(url: address)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        while item.status == .unknown {
            try? await Task.sleep(for: .milliseconds(50))
            guard serial == self.serial else { return }
            if Date().timeIntervalSince(started) > Self.startLimit {
                return cancelLoading("The stream took too long.")
            }
        }
        guard item.status == .readyToPlay else {
            return cancelLoading("The stream couldn't be opened: \(Self.describe(item.error))")
        }
        // Load the part that will be needed, then ask for the exact position.
        let near = await pageNumber("window.__onlymusic.getState().currentTime") ?? 0
        await player.seek(to: Self.time(near), toleranceBefore: .zero, toleranceAfter: .zero)
        guard serial == self.serial else { return }
        await takeOver(player: player, item: item, serial: serial, started: started)
    }

    private func takeOver(player: AVPlayer, item: AVPlayerItem, serial: Int, started: Date) async {
        struct Handover: Decodable { let time: Double; let artwork: String }
        var text = ""
        let asked = Date()
        while true {
            text = await page("window.__onlymusic.yieldToNative('\(videoId)')") as? String ?? ""
            guard text == "wait", serial == self.serial else { break }
            if Date().timeIntervalSince(asked) > Self.settleLimit {
                return cancelLoading("The page was still loading the track.")
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard serial == self.serial else {
            // Cancelled while the page was answering: it has paused for nothing.
            if !text.isEmpty, text != "wait" { returnToPage(.resume, time: nil, playing: true) }
            return
        }
        guard let handover = try? JSONDecoder().decode(Handover.self, from: Data(text.utf8)) else {
            return cancelLoading("The page couldn't hand over (another track, or an ad).")
        }
        self.player = player
        state = .active
        observe(player: player, item: item)
        PlaybackAudioSession.activate()
        wantsPlaying = true
        interruptionActive = false
        tookSoundAt = Date()
        remote.install()
        contestedUntil = Date().addingTimeInterval(4)
        player.play()
        player.seek(to: Self.time(handover.time), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        publish()
        startTicking(serial: serial)
        log("started at \(Self.text(handover.time))s after \(Int(Date().timeIntervalSince(started) * 1000)) ms " +
            "session=\(PlaybackAudioSession.statusText())")
        loadArtwork(handover.artwork, serial: serial)
        if forces("play") {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if let self, serial == self.serial { self.fail("Forced for testing.") }
            }
        }
    }

    private func cancelLoading(_ reason: String) {
        serial += 1
        state = .idle
        diagnostics.nativeNote = reason + " The web player kept playing."
        log("not started: \(reason)", level: "warn")
    }

    // MARK: Transport

    /// WebKit registers for the media buttons too, and the last one to register gets them.
    private func reclaimControls() {
        guard state == .active else { return }
        remote.refresh()
        publish()
    }

    /// A media button that reached WebKit. It picks "play" or "pause" from what it believes about
    /// the page, not from native's state, so either one just means the button was pressed.
    func pageCommand(_ action: String, time: Double) {
        command(action, time: time, from: .page)
    }

    private func command(_ action: String, time: Double = 0, from source: NativeButton.Source) {
        guard state == .active else { return }
        let used = NativeButton.accepts(action, from: source, sinceTakeover: Date().timeIntervalSince(tookSoundAt),
                                        interrupted: interruptionActive)
        log("button \(action) via \(source.rawValue), playing=\(isPlaying ? 1 : 0)\(used ? "" : " -> ignored, not a press")")
        guard used else { return reclaimControls() }
        // One press can arrive both ways.
        if let last = lastCommand, last.source != source, Date().timeIntervalSince(last.at) < 0.5 { return }
        lastCommand = (source, Date())
        switch action {
        case "play" where source == .app: play()
        case "pause" where source == .app: pause()
        case "toggle" where source == .app: toggle()
        case "play", "pause":
            // The page may just have taken the sound for a moment, so `isPlaying` can't be used.
            if wantsPlaying { pause() } else { play() }
        case "seekto": seek(to: time)
        case "nexttrack": finish("next", .skip(forward: true))
        case "previoustrack": finish("previous", .skip(forward: false))
        default: break
        }
        if source != .app { reclaimControls() }
    }

    private func play() {
        guard let player else { return }
        wantsPlaying = true
        interruptionActive = false
        PlaybackAudioSession.activate()
        player.play()
    }

    private func pause() {
        wantsPlaying = false
        resumeAfterInterruption = false
        player?.pause()
    }

    private func toggle() {
        if player?.timeControlStatus == .paused { play() } else { pause() }
    }

    private func seek(to position: Double) {
        guard let player, position.isFinite else { return }
        let target = duration > 0 ? min(max(0, position), duration) : max(0, position)
        player.seek(to: Self.time(target)) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    private var position: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var duration: Double {
        let seconds = player?.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var isPlaying: Bool { player.map { $0.timeControlStatus != .paused } ?? false }

    // MARK: End

    /// The diagnostics button.
    func returnToWeb() {
        switch state {
        case .idle: break
        case .loading: cancelLoading("Cancelled.")
        case .active: finish("asked to", .resume)
        }
    }

    /// The page started by itself. `untouched`: it is where it handed over, so this was its play
    /// button (it has paused itself again) and the press is meant for native. Otherwise another
    /// track or position was picked there and the page gets the sound back.
    func pageStarted(videoId: String, untouched: Bool) {
        guard state == .active else { return }
        if untouched {
            if interruptionActive, Date().timeIntervalSince(interruptedAt) < 1 {
                // The page's start caused it, and it was reported first.
                wantsPlaying = resumeAfterInterruption
                resumeAfterInterruption = false
                interruptionActive = false
            }
            tookSoundAt = Date()
            command("play", from: .tap)
        } else {
            finish("page played", .pagePosition, playing: true)
        }
    }

    /// The page is gone or going: stops without telling it. Returns where native was.
    func pageLost() -> PlayerEvent? {
        if state == .loading { cancelLoading("The page was reloaded.") }
        guard state == .active else { return nil }
        let event = PlayerEvent(dictionary: [
            "event": "progress", "videoId": videoId, "playing": isPlaying, "currentTime": position
        ])
        log("page lost at \(Self.text(position))s")
        tearDown()
        onRelease?()
        return event
    }

    private func fail(_ reason: String) {
        guard state == .active else { return }
        diagnostics.nativeNote = reason + " The web player took over."
        log("failed: \(reason)", level: "warn")
        // A stall is still "playing"; a stream error can leave the player paused.
        finish("failed", .resume, playing: isPlaying || Date().timeIntervalSince(pausedAt) < 1.5)
    }

    private func finish(_ reason: String, _ way: Return, playing: Bool? = nil) {
        guard state == .active else { return }
        let time = position
        let playing = playing ?? isPlaying
        log("back to web (\(reason)) at \(Self.text(time))s playing=\(playing ? 1 : 0)")
        // The app must stay awake until the web player is audible.
        if UIApplication.shared.applicationState != .active { holdAwake(releaseAfter: 10) }
        tearDown()
        returnToPage(way, time: time, playing: playing)
    }

    private func returnToPage(_ way: Return, time: Double?, playing: Bool) {
        let call: String
        switch way {
        case .resume:
            call = "resumeFromNative('\(videoId)',\(time.map { String($0) } ?? "null"),\(playing))"
        case .pagePosition:
            call = "resumeFromNative('\(videoId)',null,\(playing))"
        case let .skip(forward):
            call = "skipFromNative(\(forward))"
        }
        Task { [weak self] in
            let ok = await self?.page("window.__onlymusic.\(call)") as? Bool ?? false
            self?.log("web player resumed ok=\(ok ? 1 : 0)", level: ok ? "info" : "warn")
            self?.releasedAt = Date()
            self?.onRelease?()
        }
    }

    private func tearDown() {
        serial += 1
        tickTask?.cancel()
        tickTask = nil
        statusObservation = nil
        controlObservation = nil
        // The first observer belongs to this object, the rest to the track.
        observers.dropFirst().forEach(NotificationCenter.default.removeObserver)
        observers.removeLast(observers.count - 1)
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        artwork = nil
        resumeAfterInterruption = false
        interruptionActive = false
        wantsPlaying = false
        releasedAt = Date()
        remote.remove()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        state = .idle
    }

    // MARK: Watching the player

    private func observe(player: AVPlayer, item: AVPlayerItem) {
        let serial = serial
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let text = Self.describe(item.error)
            Task { @MainActor in
                if let self, serial == self.serial { self.fail("The stream stopped working: \(text)") }
            }
        }
        controlObservation = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in
                if let self, serial == self.serial { self.controlChanged() }
            }
        }
        func add(_ name: Notification.Name, _ object: Any?, _ action: @escaping @MainActor (NativePlayback, Notification) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    if let self { action(self, note) }
                }
            })
        }
        add(.AVPlayerItemDidPlayToEndTime, item) { native, _ in native.finish("track ended", .skip(forward: true)) }
        add(.AVPlayerItemFailedToPlayToEndTime, item) { native, note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            native.fail("The stream stopped working: \(Self.describe(error))")
        }
        add(.AVPlayerItemPlaybackStalled, item) { native, _ in
            native.log("stalled at \(Self.text(native.position))s", level: "warn")
        }
        add(AVAudioSession.interruptionNotification, AVAudioSession.sharedInstance()) { $0.interrupted($1) }
        add(AVAudioSession.routeChangeNotification, AVAudioSession.sharedInstance()) { $0.routeChanged($1) }
        add(AVAudioSession.mediaServicesWereResetNotification, AVAudioSession.sharedInstance()) { native, _ in
            native.fail("iOS restarted its audio services.")
        }
    }

    private func controlChanged() {
        guard state == .active, let player else { return }
        if player.timeControlStatus == .paused { pausedAt = Date() }
        let playing = isPlaying
        Task { _ = await page("window.__onlymusic.setNativePlaying(\(playing))") }
        publish()
    }

    private func interrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            if Date().timeIntervalSince(tookSoundAt) < NativeButton.settling {
                // The page held or touched the sound a moment ago: take it back if it's wanted.
                log("interrupted by the page\(wantsPlaying ? ", playing again" : "")")
                guard wantsPlaying else { return }
                let serial = serial
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    if let self, serial == self.serial, self.wantsPlaying { self.play() }
                }
                return
            }
            interruptionActive = true
            interruptedAt = Date()
            // Not `isPlaying`: AVPlayer may already have paused, and a user's pause must hold.
            resumeAfterInterruption = wantsPlaying
            wantsPlaying = false
            log("interruption began, wasPlaying=\(resumeAfterInterruption ? 1 : 0)")
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            // `wantsPlaying` is still set only if the page caused it and playing again didn't work.
            let resume = wantsPlaying ? !isPlaying : resumeAfterInterruption && options.contains(.shouldResume)
            resumeAfterInterruption = false
            interruptionActive = false
            log("interruption ended, resume=\(resume ? 1 : 0)")
            if resume { play() }
        @unknown default:
            break
        }
    }

    private func routeChanged(_ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
        guard AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        pause()
        log("output lost, paused")
    }

    /// Every second: notices a stream that no longer moves, and keeps the lock screen right.
    private func startTicking(serial: Int) {
        tickTask = Task { [weak self] in
            var lastPosition = -1.0
            var movedAt = Date()
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, serial == self.serial, !Task.isCancelled else { return }
                let position = self.position
                if !self.isPlaying || abs(position - lastPosition) > 0.05 {
                    movedAt = Date()
                    self.releaseAwake()
                } else if Date().timeIntervalSince(movedAt) >= Self.stuckLimit {
                    self.fail("The stream didn't move for \(Int(Self.stuckLimit)) seconds.")
                    return
                } else {
                    // Silent while locked, iOS could suspend the app before the web takes over.
                    self.holdAwake(releaseAfter: nil)
                }
                lastPosition = position
                count += 1
                if count % 10 == 0 || Date() < self.contestedUntil {
                    // WebKit can take the buttons and Now Playing away.
                    self.reclaimControls()
                }
            }
        }
    }

    private func holdAwake(releaseAfter seconds: Double?) {
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Onlymusic.Native") { [weak self] in
                MainActor.assumeIsolated { self?.releaseAwake() }
            }
        }
        guard let seconds else { return }
        let held = backgroundTask
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if let self, self.backgroundTask == held { self.releaseAwake() }
        }
    }

    private func releaseAwake() {
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    // MARK: Now Playing

    private func publish() {
        guard state == .active, let player else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "Onlymusic" : title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if !artist.isEmpty { info[MPMediaItemPropertyArtist] = artist }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    private func loadArtwork(_ address: String, serial: Int) {
        guard let url = URL(string: address), url.scheme == "https" else { return }
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = UIImage(data: data),
                  let self, serial == self.serial else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.publish()
        }
    }

    // MARK: Helpers

    private func showState() {
        switch state {
        case .idle: diagnostics.playbackOwner = .web
        case .loading: diagnostics.playbackOwner = .loading
        case .active: diagnostics.playbackOwner = .native
        }
    }

    /// `ONLYMUSIC_NATIVE_FAIL=start|play` (Debug) makes that step fail.
    private func forces(_ step: String) -> Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["ONLYMUSIC_NATIVE_FAIL"] == step
        #else
        return false
        #endif
    }

    private func page(_ call: String) async -> Any? {
        try? await webView.evaluateJavaScript("(function(){try{return \(call);}catch(e){return null;}})()")
    }

    private func pageNumber(_ call: String) async -> Double? {
        (await page(call) as? NSNumber)?.doubleValue
    }

    private func log(_ message: String, level: String = "info") {
        diagnostics.appendLog(script: "native", level: level, message: message)
        Log.log(script: "native", level: level, message: message)
    }

    private nonisolated static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: max(0, seconds), preferredTimescale: 600)
    }

    private nonisolated static func text(_ seconds: Double) -> String { String(format: "%.1f", seconds) }

    /// Domain and code only: the description can contain the address.
    private nonisolated static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "unknown" }
        return "\(error.domain)#\(error.code)"
    }
}
