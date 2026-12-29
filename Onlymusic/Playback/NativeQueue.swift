import Foundation

/// Native's own copy of the page's queue. The page can't be asked at a song change: moving its place
/// makes it play (docs/NATIVE_AUDIO.md §5.3), and while locked iOS may have suspended it. No UIKit or
/// WebKit, so `scripts/tests/swift-checks` runs it on the Mac.
nonisolated struct NativeQueue {
    typealias Song = PlayerSnapshot.Song

    enum Step: Equatable {
        case song(Song)
        /// The current one from its start.
        case restart
        /// The web player goes on with this song, so that the page finds more after it. Without one,
        /// with whatever it has after the current song.
        case page(Song?)
        case stop
    }

    /// Previous starts the song again after this many seconds.
    private static let restartAfter = 3.0

    private(set) var current: Song
    private var songs: [Song] = []
    /// Of the current song, or of what follows it if it has left the queue.
    private var place = 0
    private var isListed = false
    private var repeats = PlayerSnapshot.Repeat.none
    private var autoplay = false

    /// `song` is what plays if the page has no row for it.
    init(_ snapshot: PlayerSnapshot?, playing song: Song) {
        current = snapshot?.current ?? song
        if let snapshot { update(snapshot) }
    }

    /// The page's own place in the queue is ignored: it stays where it handed over.
    mutating func update(_ snapshot: PlayerSnapshot) {
        repeats = snapshot.repeat
        autoplay = snapshot.autoplay
        songs = snapshot.items + (autoplay && repeats != .all ? snapshot.upcoming : [])
        let found = songs.firstIndex { $0.key == current.key }
            ?? songs.indices.filter { songs[$0].videoId == current.videoId }.min { abs($0 - place) < abs($1 - place) }
        isListed = found != nil
        if let found {
            place = found
            current = songs[found]
        }
    }

    mutating func move(to song: Song) {
        current = song
        let found = songs.firstIndex { $0.key == song.key } ?? songs.firstIndex { $0.videoId == song.videoId }
        isListed = found != nil
        if let found { place = found }
    }

    /// `ended`: the song played to its end, instead of next being pressed.
    func next(ended: Bool) -> Step {
        if ended, repeats == .one { return .restart }
        let after = isListed ? place + 1 : place
        if songs.indices.contains(after) {
            let isLastKnown = after == songs.count - 1 && autoplay && repeats != .all
            return isLastKnown ? .page(songs[after]) : .song(songs[after])
        }
        if repeats == .all, let first = songs.first { return first.key == current.key ? .restart : .song(first) }
        return autoplay || songs.isEmpty ? .page(nil) : .stop
    }

    func previous(position: Double) -> Step {
        if position > Self.restartAfter { return .restart }
        if songs.indices.contains(place - 1) { return .song(songs[place - 1]) }
        if repeats == .all, let last = songs.last, last.key != current.key { return .song(last) }
        return .restart
    }
}
