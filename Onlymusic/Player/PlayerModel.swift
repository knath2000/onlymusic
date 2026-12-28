import Combine
import UIKit

/// The player as the native screens see it, whichever player makes the sound. The page is always
/// the source of the queue, likes and menus; play, pause, seek and skip go to native while it owns
/// the sound and to the web player otherwise.
@MainActor
final class PlayerModel: ObservableObject {
    /// `nil` until the page can be read, and when it can't: the web player is shown then.
    @Published private(set) var snapshot: PlayerSnapshot?
    @Published private(set) var clock = PlayerClock()
    @Published var isExpanded = false
    @Published var sheet: PlayerSheet?
    @Published private(set) var toast: String?
    @Published private(set) var commentCount: Int?
    /// A song just picked here, shown until the page has it.
    @Published private var picked: PlayerSnapshot.Song?

    private let page: PagePlayer
    private let native: NativePlayback
    private var clockTask: Task<Void, Never>?
    /// Goes up with every press, so that an answer from before it isn't shown.
    private var presses = 0
    private var isPageHidden = false
    private var openTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init(page: PagePlayer, native: NativePlayback) {
        self.page = page
        self.native = native
    }

    func receive(_ snapshot: PlayerSnapshot?) {
        guard snapshot != self.snapshot else { return }
        let before = self.snapshot
        let changedSong = snapshot?.current?.videoId != before?.current?.videoId
        self.snapshot = snapshot
        showPagePlayer(snapshot == nil)
        if changedSong {
            picked = nil
            commentCount = nil
            Task { await refreshClock() }
            loadCommentCount()
        }
        if snapshot?.playerOpen == true, before?.playerOpen != true { pageOpenedPlayer() }
        if snapshot?.current == nil || snapshot?.playerVisible != true {
            isExpanded = false
            sheet = nil
        }
        if snapshot?.current != nil { startClock() } else { stopClock() }
    }

    /// The page is gone; the next snapshot brings everything back.
    func pageLost() {
        presses += 1
        snapshot = nil
        picked = nil
        isExpanded = false
        sheet = nil
        openTask?.cancel()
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
            for _ in 0..<50 where snapshot?.current == nil {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            guard snapshot?.current != nil else { return }
            isExpanded = true
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, snapshot?.playerOpen == true else { return }
            closePagePlayer()
        }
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

    var song: PlayerSnapshot.Song? { picked ?? snapshot?.current }
    /// Unknown for a song the page doesn't have yet.
    var rating: PlayerSnapshot.Like? { picked == nil || picked?.videoId == snapshot?.current?.videoId ? snapshot?.like : nil }
    var queueName: String { snapshot.map { $0.context.isEmpty ? "Up next" : $0.context } ?? "" }

    /// The song before (-1) or after (1) the current one.
    func neighbour(_ step: Int) -> PlayerSnapshot.Song? {
        guard let snapshot, let song, let index = snapshot.items.firstIndex(where: { $0.key == song.key }) else { return nil }
        if snapshot.items.indices.contains(index + step) { return snapshot.items[index + step] }
        return step > 0 && snapshot.autoplay ? snapshot.upcoming.first : nil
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
    func like() { showSignIn(); ask(.like) }
    func dislike() { showSignIn(); ask(.dislike) }
    func saveQueue() { showPage(); ask(.saveQueue) }
    func closePagePlayer() { ask(.closePlayer) }
    func selectChip(_ index: Int) { ask(.selectChip(index)) }
    func move(_ song: PlayerSnapshot.Song, to index: Int) { ask(.moveSong(key: song.key, to: index)) }

    func play(_ song: PlayerSnapshot.Song) {
        presses += 1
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
        clock = PlayerClock(position: state.elapsed, duration: state.duration, isPlaying: state.playing,
                            isMoving: state.playing && !state.buffering, at: Date())
    }
}
