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

    private let page: PagePlayer
    private let native: NativePlayback
    private var clockTask: Task<Void, Never>?
    /// Goes up with every press, so that an answer from before it isn't shown.
    private var presses = 0

    init(page: PagePlayer, native: NativePlayback) {
        self.page = page
        self.native = native
    }

    func receive(_ snapshot: PlayerSnapshot?) {
        guard snapshot != self.snapshot else { return }
        let changedSong = snapshot?.current?.videoId != self.snapshot?.current?.videoId
        self.snapshot = snapshot
        if changedSong { Task { await refreshClock() } }
        if snapshot?.current != nil { startClock() } else { stopClock() }
    }

    /// The page is gone; the next snapshot brings everything back.
    func pageLost() {
        presses += 1
        snapshot = nil
        clock = PlayerClock()
        stopClock()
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
    func like() { ask(.like) }
    func dislike() { ask(.dislike) }
    func saveQueue() { ask(.saveQueue) }
    func closePagePlayer() { ask(.closePlayer) }
    func selectChip(_ index: Int) { ask(.selectChip(index)) }
    func play(_ song: PlayerSnapshot.Song) { ask(.playSong(key: song.key)) }
    func move(_ song: PlayerSnapshot.Song, to index: Int) { ask(.moveSong(key: song.key, to: index)) }
    func run(_ item: TrackMenuItem, for song: PlayerSnapshot.Song) { ask(.runMenu(key: song.key, item: item.id)) }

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
