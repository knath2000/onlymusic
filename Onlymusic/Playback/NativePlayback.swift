import AVFoundation
import UIKit

/// Plays one track through AVPlayer when asked to from the diagnostics sheet (docs/NATIVE_AUDIO.md,
/// N1). The web player stays the default: it keeps playing until the native stream is ready, and
/// takes over again at the same position on any failure, at the end of the track, on next/previous
/// and when it is played in the page.
@MainActor
final class NativePlayback {
    /// One start, until native has the sound. Async work stops if it is no longer the current one.
    private final class Attempt {
        let track: LoadedTrack
        let startedAt = Date()
        init(_ track: LoadedTrack) { self.track = track }
    }

    private enum State {
        case idle
        case loading(Attempt)
        case active(NativeSession)
    }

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

    private let page: PagePlayer
    private let diagnostics: DiagnosticsStore
    private var state = State.idle { didSet { showState() } }
    private let appObservers = NotificationObservers()
    /// WebKit takes the lock screen back while its page pauses and while the app is being left.
    private var contestedUntil = Date.distantPast
    /// When the page last got the sound back; WebKit then interrupts the app's own session.
    private(set) var releasedAt = Date.distantPast
    private let awake = BackgroundTaskHold("Onlymusic.Native")

    private lazy var lockScreen = LockScreenControls(.init(
        play: { [weak self] in self?.press(.play, from: .app) },
        pause: { [weak self] in self?.press(.pause, from: .app) },
        toggle: { [weak self] in self?.press(.toggle, from: .app) },
        seek: { [weak self] in self?.press(.seek, time: $0, from: .app) },
        next: { [weak self] in self?.press(.next, from: .app) },
        previous: { [weak self] in self?.press(.previous, from: .app) }
    ), log: { [weak self] in self?.log($0, level: $1) })

    init(page: PagePlayer, diagnostics: DiagnosticsStore) {
        self.page = page
        self.diagnostics = diagnostics
        appObservers.add(UIApplication.willResignActiveNotification) { [weak self] _ in
            // Taking over while the app is being left would touch the session during the lock.
            guard let self else { return }
            if case .loading = self.state { self.cancelLoading("The app was left before the stream was ready.") }
            self.contestedUntil = Date().addingTimeInterval(8)
            self.reclaimControls()
        }
        appObservers.add(UIApplication.didBecomeActiveNotification) { [weak self] _ in self?.showInPage() }
    }

    /// True while native owns the sound, playing or paused.
    var ownsPlayback: Bool { session != nil }

    private var session: NativeSession? {
        if case let .active(session) = state { return session }
        return nil
    }

    private func isCurrent(_ attempt: Attempt) -> Bool {
        if case let .loading(current) = state { return current === attempt }
        return false
    }

    // MARK: Start

    /// One stream request, no retries.
    func start(_ track: LoadedTrack, vpn: Bool) async {
        guard case .idle = state else { return }
        let attempt = Attempt(track)
        state = .loading(attempt)
        diagnostics.nativeNote = nil

        let (app, address) = await MusicStreamResolver.resolve(videoId: track.page.videoId)
        diagnostics.addStreamProbe(.init(title: track.title, vpn: vpn, page: track.page, app: app))
        guard isCurrent(attempt) else { return }
        if forces("start") { return cancelLoading("Forced for testing.") }
        guard app.outcome == .ok else { return cancelLoading("YouTube refused the stream (\(app.outcome.rawValue)).") }
        guard !app.ads else { return cancelLoading("The stream came with ads.") }
        guard let address else { return cancelLoading("There is no separate audio stream.") }

        let item = AVPlayerItem(url: address)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        while item.status == .unknown {
            try? await Task.sleep(for: .milliseconds(50))
            guard isCurrent(attempt) else { return }
            if Date().timeIntervalSince(attempt.startedAt) > Self.startLimit {
                return cancelLoading("The stream took too long.")
            }
        }
        guard item.status == .readyToPlay else {
            return cancelLoading("The stream couldn't be opened: \(Self.describe(item.error))")
        }
        // Load the part that will be needed, then ask for the exact position.
        let near = await page.number(.currentTime) ?? 0
        await player.seek(to: CMTime(playbackSeconds: near), toleranceBefore: .zero, toleranceAfter: .zero)
        guard isCurrent(attempt) else { return }
        await takeOver(attempt, player: player, item: item)
    }

    private func takeOver(_ attempt: Attempt, player: AVPlayer, item: AVPlayerItem) async {
        struct Handover: Decodable { let time: Double; let artwork: String }
        var text = ""
        let asked = Date()
        while true {
            text = await page.text(.yieldToNative(videoId: attempt.track.page.videoId)) ?? ""
            guard text == "wait", isCurrent(attempt) else { break }
            if Date().timeIntervalSince(asked) > Self.settleLimit {
                return cancelLoading("The page was still loading the track.")
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard isCurrent(attempt) else {
            // Cancelled while the page was answering: it has paused for nothing.
            if !text.isEmpty, text != "wait" { returnToPage(.resume, videoId: attempt.track.page.videoId, time: nil, playing: true) }
            return
        }
        guard let handover = try? JSONDecoder().decode(Handover.self, from: Data(text.utf8)) else {
            return cancelLoading("The page couldn't hand over (another track, or an ad).")
        }
        let session = NativeSession(track: attempt.track, player: player, item: item)
        state = .active(session)
        observe(session)
        lockScreen.install()
        contestedUntil = Date().addingTimeInterval(4)
        session.play()
        player.seek(to: CMTime(playbackSeconds: handover.time), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable _ in }
        publish()
        showInPage()
        startTicking(session)
        log("started at \(Self.text(handover.time))s after \(Int(Date().timeIntervalSince(attempt.startedAt) * 1000)) ms " +
            "session=\(PlaybackAudioSession.statusText())")
        lockScreen.setArtwork(handover.artwork, track: session.videoId)
        if forces("play") {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if let self, session === self.session { self.fail("Forced for testing.") }
            }
        }
    }

    private func cancelLoading(_ reason: String) {
        state = .idle
        diagnostics.nativeNote = reason + " The web player kept playing."
        log("not started: \(reason)", level: .warn)
    }

    // MARK: Transport

    /// WebKit registers for the media buttons too, and the last one to register gets them.
    private func reclaimControls() {
        guard session != nil else { return }
        lockScreen.reassertButtons()
        publish()
    }

    private func publish() {
        if let session { lockScreen.publish(session.nowPlaying) }
    }

    /// Shows native's state in the page's player bar, which would otherwise show the paused page.
    private func showInPage() {
        guard let session else { return }
        let call = PageCall.updateNative(playing: session.isPlaying, time: session.position)
        Task { [weak self] in
            guard let self else { return }
            let connected = await self.page.ask(call)
            // Off screen the page may not answer, and nobody sees its bar.
            guard session === self.session, UIApplication.shared.applicationState == .active,
                  connected != self.diagnostics.nativeBarConnected else { return }
            self.diagnostics.nativeBarConnected = connected
            self.log(connected ? "player bar connected" : "player bar not connected: it shows the paused page",
                     level: connected ? .info : .warn)
        }
    }

    /// The native player's own buttons.
    func control(_ button: PlayIntent.Button, time: Double = 0) {
        press(button, time: time, from: .app)
    }

    /// `nil` while the web player has the sound.
    var clock: PlayerClock? {
        session.map {
            PlayerClock(position: $0.position, duration: $0.duration, isPlaying: $0.isPlaying,
                        isMoving: $0.player.timeControlStatus == .playing, at: Date())
        }
    }

    /// A media button that reached WebKit, or the page's player bar. `action` is the page's name for it.
    func pageCommand(_ action: String, time: Double, fromBar: Bool) {
        guard let button = PlayIntent.Button(rawValue: action) else { return }
        press(button, time: time, from: fromBar ? .bar : .page)
    }

    private func press(_ button: PlayIntent.Button, time: Double = 0, from source: PlayIntent.Source) {
        guard let session else { return }
        let isPlaying = session.isPlaying
        let response = session.intent.press(button, from: source, isPlaying: isPlaying, at: Date())
        log("button \(button.rawValue) via \(source.rawValue), playing=\(isPlaying ? 1 : 0) -> \(response)")
        perform(response, time: time)
        if source == .page, response != .repeated { reclaimControls() }
    }

    private func perform(_ response: PlayIntent.Response, time: Double = 0) {
        guard let session else { return }
        switch response {
        case .ignored, .repeated: break
        case .play: session.play()
        case .pause: session.player.pause()
        case .seek:
            Task { [weak self] in
                await session.seek(to: time)
                guard let self, session === self.session else { return }
                self.publish()
                self.showInPage()
            }
        case .next: finish("next", .skip(forward: true))
        case .previous: finish("previous", .skip(forward: false))
        }
    }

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
        guard let session else { return }
        if untouched {
            let isPlaying = session.isPlaying
            let response = session.intent.pressInPage(isPlaying: isPlaying, at: Date())
            log("button play in the page, playing=\(isPlaying ? 1 : 0) -> \(response)")
            perform(response)
            if response != .repeated { reclaimControls() }
        } else {
            finish("page played", .pagePosition, playing: true)
        }
    }

    /// The page is gone or going: stops without telling it. Returns where native was.
    func pageLost() -> PlayerEvent? {
        if case .loading = state { cancelLoading("The page was reloaded.") }
        guard let session else { return nil }
        let event = PlayerEvent(dictionary: [
            "event": "progress", "videoId": session.videoId, "playing": session.isPlaying, "currentTime": session.position
        ])
        log("page lost at \(Self.text(session.position))s")
        tearDown()
        onRelease?()
        return event
    }

    private func fail(_ reason: String) {
        guard let session else { return }
        diagnostics.nativeNote = reason + " The web player took over."
        log("failed: \(reason)", level: .warn)
        // A stall is still "playing"; a stream error can leave the player paused.
        finish("failed", .resume, playing: session.isPlaying || Date().timeIntervalSince(session.pausedAt) < 1.5)
    }

    private func finish(_ reason: String, _ way: Return, playing: Bool? = nil) {
        guard let session else { return }
        let time = session.position
        let playing = playing ?? session.isPlaying
        log("back to web (\(reason)) at \(Self.text(time))s playing=\(playing ? 1 : 0)")
        // The app must stay awake until the web player is audible.
        if UIApplication.shared.applicationState != .active { awake.begin(limit: 10) }
        tearDown()
        returnToPage(way, videoId: session.videoId, time: time, playing: playing)
    }

    private func returnToPage(_ way: Return, videoId: String, time: Double?, playing: Bool) {
        let call: PageCall
        switch way {
        case .resume:
            call = .resumeFromNative(videoId: videoId, time: time, playing: playing)
        case .pagePosition:
            call = .resumeFromNative(videoId: videoId, time: nil, playing: playing)
        case let .skip(forward):
            call = .skipFromNative(forward: forward)
        }
        Task { [weak self] in
            let ok = await self?.page.ask(call) ?? false
            self?.log("web player resumed ok=\(ok ? 1 : 0)", level: ok ? .info : .warn)
            self?.releasedAt = Date()
            self?.onRelease?()
        }
    }

    private func tearDown() {
        session?.end()
        releasedAt = Date()
        lockScreen.remove()
        diagnostics.nativeBarConnected = nil
        state = .idle
    }

    // MARK: Watching the player

    private func observe(_ session: NativeSession) {
        session.observations = [
            session.item.observe(\.status) { @Sendable [weak self, weak session] item, _ in
                guard item.status == .failed else { return }
                let text = Self.describe(item.error)
                Task { @MainActor in
                    if let self, let session, session === self.session { self.fail("The stream stopped working: \(text)") }
                }
            },
            session.player.observe(\.timeControlStatus) { @Sendable [weak self, weak session] _, _ in
                Task { @MainActor in
                    if let self, let session, session === self.session { self.controlChanged(session) }
                }
            }
        ]
        let item = session.item
        func add(_ name: Notification.Name, _ object: Any?,
                 _ action: @escaping @MainActor @Sendable (NativePlayback, NativeSession, Notification) -> Void) {
            session.notifications.add(name, object: object) { [weak self] note in
                if let self, let session = self.session { action(self, session, note) }
            }
        }
        add(.AVPlayerItemDidPlayToEndTime, item) { native, _, _ in native.finish("track ended", .skip(forward: true)) }
        add(.AVPlayerItemFailedToPlayToEndTime, item) { native, _, note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            native.fail("The stream stopped working: \(Self.describe(error))")
        }
        add(.AVPlayerItemPlaybackStalled, item) { native, session, _ in
            native.log("stalled at \(Self.text(session.position))s", level: .warn)
        }
        add(AVAudioSession.interruptionNotification, AVAudioSession.sharedInstance()) { $0.interrupted($1, $2) }
        add(AVAudioSession.routeChangeNotification, AVAudioSession.sharedInstance()) { $0.routeChanged($1, $2) }
        add(AVAudioSession.mediaServicesWereResetNotification, AVAudioSession.sharedInstance()) { native, _, _ in
            native.fail("iOS restarted its audio services.")
        }
    }

    private func controlChanged(_ session: NativeSession) {
        if !session.isPlaying { session.pausedAt = Date() }
        publish()
        showInPage()
    }

    private func interrupted(_ session: NativeSession, _ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            switch session.intent.interruptionBegan(at: Date()) {
            case let .causedByPage(playAgain):
                log("interrupted by the page\(playAgain ? ", playing again" : "")")
                guard playAgain else { return }
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    if let self, session === self.session, session.intent.wantsPlaying { session.play() }
                }
            case let .paused(wasWanted):
                log("interruption began, wasPlaying=\(wasWanted ? 1 : 0)")
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            let resume = session.intent.interruptionEnded(shouldResume: options.contains(.shouldResume),
                                                          isPlaying: session.isPlaying)
            log("interruption ended, resume=\(resume ? 1 : 0)")
            if resume { session.play() }
        @unknown default:
            break
        }
    }

    private func routeChanged(_ session: NativeSession, _ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
        guard AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        session.intent.outputLost()
        session.player.pause()
        log("output lost, paused")
    }

    /// Every second: notices a stream that no longer moves, and keeps the lock screen right.
    private func startTicking(_ session: NativeSession) {
        session.tickTask = Task { [weak self, weak session] in
            var lastPosition = -1.0
            var movedAt = Date()
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let session, session === self.session, !Task.isCancelled else { return }
                let position = session.position
                if !session.isPlaying || abs(position - lastPosition) > 0.05 {
                    movedAt = Date()
                    self.awake.end()
                } else if Date().timeIntervalSince(movedAt) >= Self.stuckLimit {
                    self.fail("The stream didn't move for \(Int(Self.stuckLimit)) seconds.")
                    return
                } else {
                    // Silent while locked, iOS could suspend the app before the web takes over.
                    self.awake.begin()
                }
                lastPosition = position
                self.keepSession(session)
                if UIApplication.shared.applicationState == .active { self.showInPage() }
                count += 1
                if count % 10 == 0 || Date() < self.contestedUntil {
                    // WebKit can take the buttons and Now Playing away.
                    self.reclaimControls()
                }
            }
        }
    }

    /// WebKit can change the app's audio category when its page is muted or paused.
    private func keepSession(_ session: NativeSession) {
        guard !PlaybackAudioSession.categoryIsExclusive else { return }
        let before = PlaybackAudioSession.statusText()
        PlaybackAudioSession.reapplyCategory()
        if session.isPlaying { PlaybackAudioSession.activate() }
        log("audio session restored, was \(before)", level: .warn)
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

    private func log(_ message: String, level: LogLevel = .info) {
        diagnostics.log(message, script: "native", level: level)
    }

    private nonisolated static func text(_ seconds: Double) -> String { String(format: "%.1f", seconds) }

    /// Domain and code only: the description can contain the address.
    private nonisolated static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "unknown" }
        return "\(error.domain)#\(error.code)"
    }
}
