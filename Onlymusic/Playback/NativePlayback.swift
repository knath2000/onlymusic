import AVFoundation
import UIKit

/// Plays the page's queue through AVPlayer (docs/NATIVE_AUDIO.md §5.3). The web player starts every
/// pick; native takes the sound once it plays steadily and goes on from its own copy of the queue,
/// leaving the page where it is. The web player takes over again on any failure, when native's copy of
/// the queue runs out, when another song is picked in the page, and when Web is chosen in the
/// diagnostics sheet.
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

    /// What the screens should show.
    enum Shown {
        case native(PlayerSnapshot.Song)
        /// The web player is about to play this one, or, without one, whatever it has.
        case web(PlayerSnapshot.Song?)
    }

    /// Request, playlist and stream together.
    private static let startLimit = 14.0
    private static let stuckLimit = 10.0
    /// How long the page may take to have a position worth handing over.
    private static let settleLimit = 5.0
    /// The next song's stream is asked for this far into the current one, or this close to its end.
    private static let prepareAfter = 10.0
    private static let prepareBefore = 20.0
    /// Several presses of next in a row ask for one stream.
    private static let skipPause = 0.3
    /// How long the web player may stay silent while locked, before native goes on without it.
    private static let takeLimit = 8
    private static let rescueLimit = 3
    private static let choiceKey = "playsNatively"

    /// Called after the web player got the sound back, and just before native takes it off screen.
    var onRelease: (() -> Void)?
    var onRescue: (() -> Void)?
    var onShow: ((Shown) -> Void)?

    private let page: PagePlayer
    private let diagnostics: DiagnosticsStore
    private var state = State.idle { didSet { showState() } }
    private var autoStart: NativeAutoStart { didSet { showChoice() } }
    private var rescues = 0
    private var takeTask: Task<Void, Never>?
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
        autoStart = NativeAutoStart(isChosen: UserDefaults.standard.object(forKey: Self.choiceKey) as? Bool ?? false)
        showChoice()
        appObservers.add(UIApplication.willResignActiveNotification) { [weak self] _ in
            // Taking over while the app is being left would touch the session during the lock.
            guard let self else { return }
            if case .loading = self.state { self.cancelLoading("The app was left before the stream was ready.") }
            self.contestedUntil = Date().addingTimeInterval(8)
            self.reclaimControls()
        }
        appObservers.add(UIApplication.didBecomeActiveNotification) { [weak self] _ in
            self?.showInPage()
            self?.tellPage()
        }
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

    /// Still the same song of the same session.
    private func isCurrent(_ session: NativeSession, _ change: Int) -> Bool {
        session === self.session && session.changes == change
    }

    // MARK: Choosing the player

    /// The choice in the diagnostics sheet, kept until it is changed.
    func choose(native: Bool) {
        UserDefaults.standard.set(native, forKey: Self.choiceKey)
        log("chosen: \(native ? "native" : "web")")
        autoStart.choose(native)
        diagnostics.nativeNote = nil
        // Native starts by itself with the next report from the web player.
        guard !native else { return }
        switch state {
        case .idle: break
        case .loading: cancelLoading("Web was chosen.")
        case .active: giveToWeb("web chosen")
        }
    }

    /// The web player's state, about once a second while it has the sound and the app is open.
    func webIs(_ web: WebNowPlaying) {
        guard case .idle = state, takeTask == nil,
              autoStart.shouldStart(web, appIsOpen: UIApplication.shared.applicationState == .active, at: Date()) else { return }
        Task {
            guard let track = await page.decode(LoadedTrack.self, from: .loadedTrack), track.page.videoId == web.videoId else { return }
            await start(track)
        }
    }

    // MARK: Start

    private func start(_ track: LoadedTrack) async {
        // The page's answer took a moment.
        guard case .idle = state, takeTask == nil, autoStart.isChosen,
              UIApplication.shared.applicationState == .active else { return }
        let attempt = Attempt(track)
        let videoId = track.page.videoId
        state = .loading(attempt)

        let (answer, summary) = await NativeStream.open(videoId, forced: forces("start"))
        log("stream: \(summary)")
        guard isCurrent(attempt) else { return }
        guard case let .ready(item) = answer else {
            if case let .failed(reason, refused) = answer { couldNotStart(reason, videoId: videoId, refused: refused) }
            return
        }
        let snapshot = await page.text(.snapshot).flatMap { PlayerSnapshot(json: $0) }
        guard isCurrent(attempt) else { return }
        let song = PlayerSnapshot.Song(key: "p0:" + videoId, videoId: videoId, title: track.title, artist: track.artist,
                                       subtitle: track.artist, length: "", artwork: "", hasVideo: false)
        let session = NativeSession(queue: NativeQueue(snapshot, playing: song), pageVideoId: videoId)
        session.setItem(item)
        defer { if session !== self.session { session.end() } }
        while item.status == .unknown {
            try? await Task.sleep(for: .milliseconds(50))
            guard isCurrent(attempt) else { return }
            if Date().timeIntervalSince(attempt.startedAt) > Self.startLimit {
                return couldNotStart("The stream took too long.", videoId: videoId)
            }
        }
        guard item.status == .readyToPlay else {
            return couldNotStart("The stream couldn't be opened: \(Self.describe(item.error))", videoId: videoId)
        }
        // Load the part that will be needed, then ask for the exact position.
        let near = await page.number(.currentTime) ?? 0
        await session.player.seek(to: CMTime(playbackSeconds: near), toleranceBefore: .zero, toleranceAfter: .zero)
        guard isCurrent(attempt) else { return }
        await takeOver(attempt, session: session)
    }

    private func takeOver(_ attempt: Attempt, session: NativeSession) async {
        struct Handover: Decodable { let time: Double; let artwork: String }
        let videoId = session.pageVideoId
        var text = ""
        let asked = Date()
        while true {
            text = await page.text(.yieldToNative(videoId: videoId)) ?? ""
            guard text == "wait", isCurrent(attempt) else { break }
            if Date().timeIntervalSince(asked) > Self.settleLimit {
                return couldNotStart("The page was still loading the track.", videoId: videoId)
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard isCurrent(attempt) else {
            // Cancelled while the page was answering: it has paused for nothing.
            if !text.isEmpty, text != "wait" { askWeb(.resumeFromNative(videoId: videoId, time: nil, playing: true)) }
            return
        }
        guard let handover = try? JSONDecoder().decode(Handover.self, from: Data(text.utf8)) else {
            return couldNotStart("The page couldn't hand over (another track, or an ad).", videoId: videoId)
        }
        activate(session)
        contestedUntil = Date().addingTimeInterval(4)
        session.play()
        session.player.seek(to: CMTime(playbackSeconds: handover.time), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable _ in }
        autoStart.succeeded()
        diagnostics.nativeNote = nil
        songChanged(artwork: handover.artwork)
        log("started at \(Self.text(handover.time))s after \(Int(Date().timeIntervalSince(attempt.startedAt) * 1000)) ms " +
            "session=\(PlaybackAudioSession.statusText())")
        failForTesting(session)
    }

    private func activate(_ session: NativeSession) {
        state = .active(session)
        observe(session)
        lockScreen.install()
        startTicking(session)
    }

    /// The web player keeps the song.
    private func couldNotStart(_ reason: String, videoId: String, refused: Bool = false) {
        cancelLoading(reason)
        noteFailure(videoId, refused: refused)
    }

    private func noteFailure(_ videoId: String, refused: Bool) {
        if refused { autoStart.refused(videoId, at: Date()) } else { autoStart.failed(videoId) }
        if let until = autoStart.pausedUntil, refused {
            log("too many refusals: web only until \(until.formatted(date: .omitted, time: .shortened))", level: .warn)
        }
    }

    private func cancelLoading(_ reason: String) {
        state = .idle
        diagnostics.nativeNote = reason + " The web player kept playing."
        log("not started: \(reason)", level: .warn)
    }

    // MARK: Songs

    /// The page's queue, whenever it changes.
    func queueChanged(_ snapshot: PlayerSnapshot) {
        guard let session else { return }
        session.queue.update(snapshot)
        dropOldPreparation(session)
    }

    /// A song picked on the native screens. False if native doesn't have the sound.
    func play(_ song: PlayerSnapshot.Song) -> Bool {
        guard let session else { return false }
        log("picked in the queue")
        session.intent.songPicked()
        go(to: song, in: session, ended: false)
        return true
    }

    private func take(_ step: NativeQueue.Step, ended: Bool) {
        guard let session else { return }
        if !ended { session.intent.songPicked() }
        switch step {
        case let .song(song):
            go(to: song, in: session, ended: ended)
        case .restart:
            restart(session)
        case let .page(song?):
            log("the web player goes on, to find more songs")
            giveToWeb("queue", song: song, time: 0, playing: true)
        case .page(nil):
            if session.song.videoId == session.pageVideoId {
                skipInPage(session)
            } else {
                // The page finds the next song at the end of this one.
                giveToWeb("queue", song: session.song, time: max(0, session.duration - 1), playing: true)
            }
        case .stop:
            guard ended else { return }
            log("end of the queue")
            session.player.pause()
            session.intent.queueEnded()
            restart(session)
        }
    }

    /// To the start of the song, playing if that is wanted.
    private func restart(_ session: NativeSession) {
        Task { [weak self] in
            await session.seek(to: 0)
            guard let self, session === self.session else { return }
            if session.intent.wantsPlaying { session.play() }
            self.publish()
            self.showInPage()
        }
    }

    private func go(to song: PlayerSnapshot.Song, in session: NativeSession, ended: Bool) {
        session.changes += 1
        let change = session.changes
        let next = session.preparation?.song.videoId == song.videoId ? session.preparation : nil
        if next == nil { session.dropPreparation() }
        session.preparation = nil
        session.forgetSeek()
        session.queue.move(to: song)
        log("song change (\(ended ? "ended" : "picked")) prepared=\(next?.item != nil ? 1 : 0) " +
            "app=\(UIApplication.shared.applicationState == .active ? "open" : "away")")
        if let item = next?.item {
            // At the end of a song the player has gone on by itself.
            if !ended { session.player.advanceToNextItem() }
            begin(item, in: session)
            songChanged()
            return
        }
        session.clearItem()
        songChanged()
        // Silent while locked, iOS could suspend the app before the stream is there.
        awake.begin()
        Task { [weak self] in
            let answer: NativeStream.Answer
            if let next {
                answer = await next.task.value
            } else {
                if !ended { try? await Task.sleep(for: .seconds(Self.skipPause)) }
                guard let self, self.isCurrent(session, change) else { return }
                answer = await self.open(song)
            }
            guard let self, self.isCurrent(session, change) else { return }
            switch answer {
            case let .ready(item):
                self.begin(item, in: session)
                self.publish()
            case let .failed(reason, refused):
                self.fail(reason, refused: refused)
            }
        }
    }

    private func begin(_ item: AVPlayerItem, in session: NativeSession) {
        session.setItem(item)
        watch(item, in: session)
        if session.intent.wantsPlaying { session.play() }
    }

    private func open(_ song: PlayerSnapshot.Song) async -> NativeStream.Answer {
        let (answer, summary) = await NativeStream.open(song.videoId, forced: forces("next"))
        log("stream: \(summary)")
        return answer
    }

    /// Everything that shows a song, at once and without waiting for the page.
    private func songChanged(artwork: String? = nil) {
        guard let session else { return }
        onShow?(.native(session.song))
        publish()
        let address = session.song.artwork.isEmpty ? artwork ?? "" : session.song.artwork
        lockScreen.setArtwork(ArtworkStore.sharp(address), track: session.song.videoId)
        showInPage()
        tellPage()
    }

    /// The page asks for the song's like button, lyrics and comments. Off screen nobody sees them.
    private func tellPage() {
        guard let session, UIApplication.shared.applicationState == .active else { return }
        let isPages = session.song.videoId == session.pageVideoId
        Task { await page.ask(.follow(isPages ? "" : session.song.videoId)) }
    }

    /// Finds the next song's stream once, some way into the current one.
    private func prepare(_ session: NativeSession) {
        guard session.preparation == nil, session.item != nil, case let .song(song) = session.queue.next(ended: true),
              session.position >= Self.prepareAfter
                || (session.duration > 0 && session.duration - session.position < Self.prepareBefore) else { return }
        let preparation = NativeSession.Preparation(song: song, task: Task { await open(song) })
        session.preparation = preparation
        Task { [weak self] in
            guard case let .ready(item) = await preparation.task.value,
                  let self, session === self.session, session.preparation === preparation else { return }
            preparation.item = item
            session.queueUp(item)
        }
    }

    private func dropOldPreparation(_ session: NativeSession) {
        guard let preparation = session.preparation else { return }
        if case let .song(song) = session.queue.next(ended: true), song.videoId == preparation.song.videoId { return }
        log("the next song has changed")
        session.dropPreparation()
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
            PlayerClock(position: $0.position, duration: $0.duration, isPlaying: $0.isPlaying, isMoving: $0.isMoving, at: Date())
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
        case .play: if session.item != nil { session.play() } else { publish() }
        case .pause: session.player.pause()
        case .seek:
            Task { [weak self] in
                await session.seek(to: time)
                guard let self, session === self.session else { return }
                self.publish()
                self.showInPage()
            }
        case .next: take(session.queue.next(ended: false), ended: false)
        case .previous: take(session.queue.previous(position: session.position), ended: false)
        }
    }

    // MARK: Back to the web player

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
            log("back to web (page played)")
            tearDown()
            onShow?(.web(nil))
            askWeb(.resumeFromNative(videoId: videoId, time: nil, playing: true))
        }
    }

    /// The page is gone or going: stops without telling it. Returns where native was.
    func pageLost() -> PlayerEvent? {
        takeTask?.cancel()
        takeTask = nil
        if case .loading = state { cancelLoading("The page was reloaded.") }
        guard let session else { return nil }
        let event = PlayerEvent(dictionary: [
            "event": "progress", "videoId": session.song.videoId, "playing": session.isPlaying, "currentTime": session.position
        ])
        log("page lost at \(Self.text(session.position))s")
        tearDown()
        onShow?(.web(nil))
        onRelease?()
        return event
    }

    private func fail(_ reason: String, refused: Bool = false) {
        guard let session else { return }
        diagnostics.nativeNote = reason + " The web player took over."
        log("failed: \(reason)", level: .warn)
        noteFailure(session.song.videoId, refused: refused)
        // A stall is still "playing"; a stream error can leave the player paused.
        giveToWeb("failed", playing: session.isPlaying || Date().timeIntervalSince(session.pausedAt) < 1.5)
    }

    /// The web player plays `song` from `time`; by default the current one from where native is.
    private func giveToWeb(_ reason: String, song: PlayerSnapshot.Song? = nil, time: Double? = nil, playing: Bool? = nil) {
        guard let session else { return }
        let song = song ?? session.song
        let time = time ?? session.position
        let playing = playing ?? session.isPlaying
        log("back to web (\(reason)) at \(Self.text(time))s playing=\(playing ? 1 : 0) " +
            "same=\(song.videoId == session.pageVideoId ? 1 : 0)")
        var queue = session.queue
        queue.move(to: song)
        stayAwake()
        tearDown()
        onShow?(.web(song))
        askWeb(.takeSong(key: song.key, videoId: song.videoId, time: time, playing: playing), rescuing: playing ? queue : nil)
    }

    private func skipInPage(_ session: NativeSession) {
        log("back to web (next)")
        stayAwake()
        tearDown()
        onShow?(.web(nil))
        askWeb(.skipFromNative(forward: true))
    }

    /// The app must stay awake until the web player is audible.
    private func stayAwake() {
        if UIApplication.shared.applicationState != .active { awake.begin(limit: 25) }
    }

    /// `rescuing`: if the web player stays silent while locked, native goes on with the song after.
    private func askWeb(_ call: PageCall, rescuing queue: NativeQueue? = nil) {
        takeTask?.cancel()
        takeTask = Task { [weak self] in
            guard let self else { return }
            await self.page.ask(.takeBack)
            let ok = await self.page.ask(call)
            guard !Task.isCancelled else { return }
            self.log("web player resumed ok=\(ok ? 1 : 0)", level: ok ? .info : .warn)
            self.releasedAt = Date()
            self.onRelease?()
            if let queue, await !self.webIsHeard(asked: ok), !Task.isCancelled { await self.rescue(queue) }
            if !Task.isCancelled { self.takeTask = nil }
        }
    }

    /// False only if nothing is heard for a while with the app away.
    private func webIsHeard(asked ok: Bool) async -> Bool {
        var last: WebNowPlaying?
        for _ in 0..<(ok ? Self.takeLimit : 1) {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, case .idle = state else { return true }
            let web = await page.decode(WebNowPlaying.self, from: .nowPlaying)
            if let web, let last, web.playing, !web.buffering, web.videoId == last.videoId, web.elapsed > last.elapsed + 0.3 { return true }
            last = web
        }
        return UIApplication.shared.applicationState == .active
    }

    private func rescue(_ queue: NativeQueue) async {
        guard rescues < Self.rescueLimit, autoStart.isChosen, autoStart.pausedUntil == nil,
              case let .song(song) = queue.next(ended: false) else {
            return log("the web player is silent, and native can't go on", level: .warn)
        }
        rescues += 1
        log("the web player is silent: native goes on with the next song", level: .warn)
        let pageVideoId = await page.text(.holdForNative) ?? ""
        guard !Task.isCancelled, case .idle = state else { return }
        onRescue?()
        let session = NativeSession(queue: queue, pageVideoId: pageVideoId)
        activate(session)
        go(to: song, in: session, ended: true)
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
        session.playerObservation = session.player.observe(\.timeControlStatus) { @Sendable [weak self, weak session] _, _ in
            Task { @MainActor in
                if let self, let session, session === self.session { self.controlChanged(session) }
            }
        }
        func add(_ name: Notification.Name,
                 _ action: @escaping @MainActor @Sendable (NativePlayback, NativeSession, Notification) -> Void) {
            session.notifications.add(name, object: AVAudioSession.sharedInstance()) { [weak self] note in
                if let self, let session = self.session { action(self, session, note) }
            }
        }
        add(AVAudioSession.interruptionNotification) { $0.interrupted($1, $2) }
        add(AVAudioSession.routeChangeNotification) { $0.routeChanged($1, $2) }
        add(AVAudioSession.mediaServicesWereResetNotification) { native, _, _ in native.fail("iOS restarted its audio services.") }
        if let item = session.item { watch(item, in: session) }
    }

    /// Replaces the last song's.
    private func watch(_ item: AVPlayerItem, in session: NativeSession) {
        session.itemNotifications = NotificationObservers()
        // Also what it already is: a prepared stream can have failed by now.
        session.itemObservation = item.observe(\.status, options: .initial) { @Sendable [weak self, weak session] item, _ in
            guard item.status == .failed else { return }
            let text = Self.describe(item.error)
            Task { @MainActor in
                if let self, let session, session === self.session, session.item === item { self.fail("The stream stopped working: \(text)") }
            }
        }
        func add(_ name: Notification.Name,
                 _ action: @escaping @MainActor @Sendable (NativePlayback, NativeSession, Notification) -> Void) {
            session.itemNotifications.add(name, object: item) { [weak self, weak session, weak item] note in
                if let self, let session, session === self.session, let item, session.item === item { action(self, session, note) }
            }
        }
        add(.AVPlayerItemDidPlayToEndTime) { native, session, _ in native.take(session.queue.next(ended: true), ended: true) }
        add(.AVPlayerItemFailedToPlayToEndTime) { native, _, note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            native.fail("The stream stopped working: \(Self.describe(error))")
        }
        add(.AVPlayerItemPlaybackStalled) { native, session, _ in
            native.log("stalled at \(Self.text(session.position))s", level: .warn)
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
            var lastChange = session?.changes
            var movedAt = Date()
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let session, session === self.session, !Task.isCancelled else { return }
                let position = session.position
                if !session.isPlaying || abs(position - lastPosition) > 0.05 || lastChange != session.changes {
                    movedAt = Date()
                    if session.item != nil { self.awake.end() }
                    if position >= Self.prepareAfter { self.rescues = 0 }
                } else if Date().timeIntervalSince(movedAt) >= Self.stuckLimit {
                    self.fail("The stream didn't move for \(Int(Self.stuckLimit)) seconds.")
                    return
                } else {
                    // Silent while locked, iOS could suspend the app before the web takes over.
                    self.awake.begin()
                }
                lastPosition = position
                lastChange = session.changes
                session.holdAtEnd()
                self.prepare(session)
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

    private func showChoice() {
        diagnostics.playsNatively = autoStart.isChosen
        diagnostics.nativePausedUntil = autoStart.pausedUntil
    }

    private func failForTesting(_ session: NativeSession) {
        guard forces("play") else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if let self, session === self.session { self.fail("Forced for testing.") }
        }
    }

    /// `ONLYMUSIC_NATIVE_FAIL=start|play|next` (Debug) makes that step fail; `next` is every song after
    /// the first.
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
