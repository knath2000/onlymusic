import Combine
import UIKit

/// The player as the native screens see it, whichever player makes the sound. The page is always
/// the source of the queue, likes and menus; play, pause, seek and skip go to native while it owns
/// the sound and to the web player otherwise.
@MainActor
final class PlayerModel: ObservableObject {
    /// `nil` until the page can be read, and when it can't. The current song is native's while that has
    /// the sound: the page stays on another one.
    @Published private(set) var snapshot: PlayerSnapshot?
    /// Decides which player is on screen.
    @Published private var presence = PlayerPresence()
    @Published private(set) var clock = PlayerClock()
    @Published var isExpanded = false {
        didSet { if !isExpanded, oldValue { uncoverPage() } }
    }
    @Published var sheet: PlayerSheet?
    @Published private(set) var toast: String?
    @Published private(set) var commentCount: Int?
    /// A song just picked here, shown until the page has it.
    @Published private var picked: PlayerSnapshot.Song?

    /// As the page sent it.
    private var pageSnapshot: PlayerSnapshot?
    /// Native's song, and the one it gave to the web player until the page is on it.
    private var nativeSong: PlayerSnapshot.Song?
    private var handoverTask: Task<Void, Never>?

    private let page: PagePlayer
    private let native: NativePlayback
    private let log: (String) -> Void
    private let appObservers = NotificationObservers()
    private var presenceTask: Task<Void, Never>?
    private var rereadAt = Date.distantPast
    private var clockTask: Task<Void, Never>?
    /// Goes up with every press, so that an answer from before it isn't shown.
    private var presses = 0
    private var isPageHidden = false
    /// Runs while the page's own player is opening, until it has been closed again.
    private var openTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init(page: PagePlayer, native: NativePlayback, log: @escaping (String) -> Void) {
        self.page = page
        self.native = native
        self.log = log
        appObservers.add(UIApplication.didBecomeActiveNotification) { [weak self] _ in self?.reread() }
        native.onShow = { [weak self] in self?.show($0) }
    }

    func receive(_ snapshot: PlayerSnapshot?) {
        guard snapshot != pageSnapshot else { return }
        let before = pageSnapshot
        pageSnapshot = snapshot
        if let snapshot { native.queueChanged(snapshot) }
        if !native.ownsPlayback, let nativeSong, snapshot?.current?.videoId == nativeSong.videoId { self.nativeSong = nil }
        apply()
        // Another song can be picked before the page's player has been closed.
        let isNew = before?.playerOpen != true || snapshot?.current?.videoId != before?.current?.videoId
        if snapshot?.playerOpen == true, snapshot?.current != nil || before?.playerOpen != true, isNew { pageOpenedPlayer() }
    }

    private func show(_ shown: NativePlayback.Shown) {
        handoverTask?.cancel()
        switch shown {
        case let .native(song):
            nativeSong = song
        case let .web(song):
            nativeSong = song?.videoId == pageSnapshot?.current?.videoId ? nil : song
            // The page can load the song's other version, or fail to.
            if nativeSong != nil {
                handoverTask = Task {
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled else { return }
                    nativeSong = nil
                    apply()
                }
            }
        }
        apply()
        if let known = native.clock { clock = known }
    }

    /// Everything on screen comes from here.
    private func apply() {
        let snapshot = pageSnapshot?.showing(nativeSong)
        guard snapshot != self.snapshot else { return }
        let shown = presence.song
        self.snapshot = snapshot
        updatePresence()
        if let song = presence.song, song.videoId != shown?.videoId {
            picked = nil
            commentCount = nil
            Task { await refreshClock() }
            loadCommentCount()
        }
    }

    /// Shows this player or the web one, never neither.
    private func updatePresence() {
        let wasShown = presence.song != nil, wasWaiting = presence.isWaiting
        presence.update(snapshot, at: Date())
        let isShown = presence.song != nil
        presenceTask?.cancel()
        if presence.isWaiting {
            presenceTask = Task {
                try? await Task.sleep(for: .seconds(PlayerPresence.patience))
                if !Task.isCancelled { updatePresence() }
            }
        }
        if presence.isWaiting != wasWaiting || isShown != wasShown { logPresence(isShown) }
        guard isShown != wasShown else { return }
        showPagePlayer(!isShown)
        if isShown {
            startClock()
        } else {
            picked = nil
            isExpanded = false
            sheet = nil
            stopClock()
        }
    }

    /// No titles: the log can be copied out of the app.
    private func logPresence(_ isShown: Bool) {
        let state = !isShown ? "hidden" : presence.isWaiting ? "kept" : "shown"
        let reason = PlayerPresence.missing(in: snapshot).map { ": \($0.rawValue)" } ?? ""
        log("\(state)\(reason) items=\(snapshot?.items.count ?? -1) position=\(snapshot?.position ?? -1) " +
            "open=\(snapshot?.playerOpen == true ? 1 : 0)")
    }

    /// Asks the page instead of waiting for its next report.
    private func reread() {
        rereadAt = Date()
        Task {
            // No answer says nothing about the page's player.
            if let json = await page.text(.snapshot) { receive(PlayerSnapshot(json: json)) }
        }
    }

    /// The page is gone; the next snapshot brings everything back.
    func pageLost() {
        presses += 1
        snapshot = nil
        pageSnapshot = nil
        nativeSong = nil
        handoverTask?.cancel()
        presence = PlayerPresence()
        presenceTask?.cancel()
        picked = nil
        isExpanded = false
        sheet = nil
        openTask?.cancel()
        openTask = nil
        // A new page starts with its own player shown.
        isPageHidden = false
        clock = PlayerClock()
        stopClock()
    }

    /// A song was opened in the page: its player opens, unseen, and this one takes its place. The page
    /// opens it before it has the song, and closing it at once would cancel the song.
    private func pageOpenedPlayer() {
        openTask?.cancel()
        openTask = Task {
            var hasExpanded = false
            // After quick picks the queue can stay empty while the song plays.
            for _ in 0..<25 {
                if snapshot?.current != nil, !hasExpanded {
                    hasExpanded = true
                    isExpanded = true
                }
                if snapshot?.row != nil { break }
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            openTask = nil
            if snapshot?.current != nil, snapshot?.playerOpen == true { closePagePlayer() }
        }
    }

    /// The page's player is invisible but covers the page, so it can't stay open behind the mini bar.
    private func uncoverPage() {
        if openTask == nil, presence.song != nil, snapshot?.playerOpen == true { closePagePlayer() }
    }

    private func showPagePlayer(_ shown: Bool) {
        guard isPageHidden == shown else { return }
        isPageHidden = !shown
        ask(.showNative(!shown))
    }

    /// Kept by the page, so opening the comments doesn't ask again.
    private func loadCommentCount() {
        guard let videoId = snapshot?.current?.videoId, snapshot?.hasComments == true else { return }
        Task {
            // Not for songs that are skipped.
            try? await Task.sleep(for: .seconds(1.5))
            guard isExpanded, snapshot?.current?.videoId == videoId,
                  let answer = await comments(), answer.videoId == videoId,
                  snapshot?.current?.videoId == videoId else { return }
            commentCount = answer.count
        }
    }

    // MARK: What is shown

    /// `nil`: the web player is shown.
    var song: PlayerSnapshot.Song? { picked ?? presence.song }
    /// Unknown for a song the page doesn't have yet.
    var rating: PlayerSnapshot.Like? { picked == nil || picked?.videoId == snapshot?.current?.videoId ? snapshot?.knownLike : nil }
    var queueName: String { snapshot.map { $0.context.isEmpty ? "Up next" : $0.context } ?? "" }

    /// The song before (-1) or after (1) the current one.
    func neighbour(_ step: Int) -> PlayerSnapshot.Song? {
        guard let snapshot, let song else { return nil }
        let songs = snapshot.items + (snapshot.autoplay ? snapshot.upcoming : [])
        guard let index = songs.firstIndex(where: { $0.key == song.key }), songs.indices.contains(index + step) else { return nil }
        return songs[index + step]
    }

    private func say(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: Sound

    func togglePlaying() {
        var expected = clock
        expected.position = clock.position(at: Date())
        expected.isPlaying.toggle()
        expected.isMoving = expected.isPlaying
        perform(expected.isPlaying ? .play : .pause, on: expected.isPlaying ? .remotePlay : .remotePause, showing: expected)
    }

    func seek(to position: Double) {
        var expected = clock
        expected.position = max(0, position)
        perform(.seek, time: position, on: .remoteSeek(position), showing: expected)
    }

    func next() { perform(.next, on: .next, showing: nil) }
    func previous() { perform(.previous, on: .previous, showing: nil) }

    /// `expected` is shown at once, until the player answers.
    private func perform(_ button: PlayIntent.Button, time: Double = 0, on call: PageCall, showing expected: PlayerClock?) {
        presses += 1
        if var expected {
            expected.at = Date()
            clock = expected
        }
        if native.ownsPlayback {
            native.control(button, time: time)
        } else {
            Task { await page.ask(call) }
        }
    }

    // MARK: The page

    func toggleShuffle() { ask(.toggleShuffle) }
    func cycleRepeat() { ask(.cycleRepeat) }
    func toggleAutoplay() { ask(.toggleAutoplay) }
    /// The page refuses if it isn't about this song.
    func like() { rate(PageCall.like) }
    func dislike() { rate(PageCall.dislike) }

    private func rate(_ call: (String) -> PageCall) {
        guard rating != nil, let song else { return }
        showSignIn()
        ask(call(song.videoId))
    }

    func saveQueue() { showPage(); ask(.saveQueue) }
    func closePagePlayer() { ask(.closePlayer) }
    func selectChip(_ index: Int) { ask(.selectChip(index)) }
    func move(_ song: PlayerSnapshot.Song, to index: Int) { ask(.moveSong(key: song.key, to: index)) }

    func play(_ song: PlayerSnapshot.Song) {
        presses += 1
        if native.play(song) { return }
        picked = song
        commentCount = nil
        clock = PlayerClock(isPlaying: true, at: Date())
        Task {
            let done = await page.ask(.playSong(key: song.key))
            // Long enough for a slow connection.
            if done { try? await Task.sleep(for: .seconds(6)) }
            if picked == song { picked = nil }
        }
    }

    func run(_ item: TrackMenuItem, for song: PlayerSnapshot.Song) {
        switch item.icon {
        case "QUEUE_PLAY_NEXT": say("Song will play next")
        case "ADD_TO_REMOTE_QUEUE": say("Song added to queue")
        case "MIX", "REMOVE": break
        case "BOOKMARK_BORDER", "BOOKMARK", "KEEP", "KEEP_OFF", "FAVORITE", "UNFAVORITE": showSignIn()
        // The page answers these: another page, or a dialog.
        default: showPage()
        }
        ask(.runMenu(key: song.key, item: item.id))
    }

    /// Runs the row with YouTube's name for its icon.
    func runFromMenu(_ icon: String, for song: PlayerSnapshot.Song) {
        Task {
            guard let item = await menu(for: song).first(where: { $0.icon == icon }) else { return }
            run(item, for: song)
        }
    }

    private func showPage() {
        sheet = nil
        isExpanded = false
    }

    /// Signed out, the page answers with its sign-in dialog.
    private func showSignIn() {
        if snapshot?.signedIn != true { showPage() }
    }

    func menu(for song: PlayerSnapshot.Song) async -> [TrackMenuItem] {
        await page.decode([TrackMenuItem].self, from: .menu(key: song.key)) ?? []
    }

    func lyrics() async -> Lyrics? { await page.load(Lyrics.self, from: .lyrics) }
    func comments() async -> Comments? { await page.load(Comments.self, from: .comments) }

    private func ask(_ call: PageCall) {
        Task { await page.ask(call) }
    }

    // MARK: Clock

    private func startClock() {
        guard clockTask == nil else { return }
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                // Off screen nobody sees it.
                if UIApplication.shared.applicationState == .active { await self.refreshClock() }
            }
        }
    }

    private func stopClock() {
        clockTask?.cancel()
        clockTask = nil
    }

    private func refreshClock() async {
        if let known = native.clock {
            clock = known
            return
        }
        let before = presses
        guard let state = await page.decode(WebNowPlaying.self, from: .nowPlaying), before == presses,
              !native.ownsPlayback else { return }
        native.webIs(state)
        // A report was missed. The song can also be the page's other version of it, so not every time.
        if !state.videoId.isEmpty, state.videoId != snapshot?.current?.videoId,
           Date().timeIntervalSince(rereadAt) > 5 { reread() }
        clock = PlayerClock(position: state.elapsed, duration: state.duration, isPlaying: state.playing,
                            isMoving: state.playing && !state.buffering, at: Date())
    }
}
