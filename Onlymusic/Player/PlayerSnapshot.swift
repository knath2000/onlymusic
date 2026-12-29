import Foundation

/// What `player.js` read from the page: the queue, the current song and the player's settings
/// (docs/USERSCRIPTS.md §5). No UIKit or WebKit, so `scripts/tests/swift-checks` runs it on the Mac.
nonisolated struct PlayerSnapshot: Decodable, Equatable {
    struct Song: Decodable, Equatable, Identifiable {
        /// Names this place in the queue; for asking the page to do something with it.
        let key: String
        let videoId: String
        let title: String
        let artist: String
        /// Artist, album and year.
        let subtitle: String
        /// As shown, such as "3:34".
        let length: String
        let artwork: String
        let hasVideo: Bool

        var id: String { key }
    }

    enum Repeat: String, Decodable {
        case none = "NONE", all = "ALL", one = "ONE"
    }

    enum Like: String, Decodable {
        case like = "LIKE", dislike = "DISLIKE", indifferent = "INDIFFERENT"
    }

    struct Chip: Decodable, Equatable {
        let title: String
        let selected: Bool
    }

    /// In the page's own points, from the web view's top left.
    struct Frame: Decodable, Equatable {
        let x, y, width, height: Double
    }

    let signedIn: Bool
    private(set) var currentKey: String
    /// The current song while it has no row in the queue: just after it was picked in the page.
    private(set) var loaded: Song?
    /// The page's own place in the queue. Can be wrong, so it is only for the log.
    let position: Int?
    let items: [Song]
    /// What autoplay adds after the queue.
    let upcoming: [Song]
    /// Where the queue comes from, such as "Right Foot Creep Mix".
    let context: String
    let autoplay: Bool
    let shuffle: Bool
    let `repeat`: Repeat
    let chips: [Chip]
    /// The song `like`, `hasLyrics` and `hasComments` are about: the page can still be on another one.
    let about: String
    let like: Like
    private(set) var hasLyrics: Bool
    private(set) var hasComments: Bool
    /// The page's own player is open, not just its mini bar.
    let playerOpen: Bool
    /// The page shows a player at all.
    private(set) var playerVisible: Bool
    /// The page's mini player bar.
    let bar: Frame?

    var current: Song? { row ?? (loaded?.key == currentKey ? loaded : nil) }
    var row: Song? { items.first { $0.key == currentKey } ?? upcoming.first { $0.key == currentKey } }
    /// `nil` if the page doesn't know it for the current song.
    var knownLike: Like? { current?.videoId == about ? like : nil }

    /// With native's song as the current one. The page stays on the song it handed over.
    func showing(_ song: Song?) -> PlayerSnapshot {
        guard let song else { return self }
        var copy = self
        copy.currentKey = song.key
        if copy.row?.videoId != song.videoId {
            // The page has moved it since, or it has left the queue.
            copy.currentKey = (items + upcoming).first { $0.videoId == song.videoId }?.key ?? "p0:" + song.videoId
        }
        copy.loaded = copy.row == nil ? Song(key: copy.currentKey, videoId: song.videoId, title: song.title, artist: song.artist,
                                             subtitle: song.subtitle, length: song.length, artwork: song.artwork,
                                             hasVideo: song.hasVideo) : nil
        copy.playerVisible = true
        if about != song.videoId {
            copy.hasLyrics = false
            copy.hasComments = false
        }
        return copy
    }

    /// `nil` if the page couldn't be read: the web player is shown then.
    init?(json: String) {
        struct Ready: Decodable { let ready: Bool }
        let data = Data(json.utf8)
        guard (try? JSONDecoder().decode(Ready.self, from: data))?.ready == true,
              let decoded = try? JSONDecoder().decode(PlayerSnapshot.self, from: data) else { return nil }
        self = decoded
    }
}

/// Whether the native player is shown, and with which song. Exactly one player is on screen: the web
/// player is hidden only while there is a song here.
nonisolated struct PlayerPresence {
    /// Raw values are for the log.
    enum Missing: String {
        case unreadable, notVisible = "not visible", noSong = "no current song"
    }

    /// How long the last song stays while the page changes songs.
    static let patience = 3.0

    private(set) var song: PlayerSnapshot.Song?
    private var missingSince: Date?

    /// The song is missing and the last one is still shown.
    var isWaiting: Bool { missingSince != nil }

    static func missing(in snapshot: PlayerSnapshot?) -> Missing? {
        guard let snapshot else { return .unreadable }
        if !snapshot.playerVisible { return .notVisible }
        return snapshot.current == nil ? .noSong : nil
    }

    mutating func update(_ snapshot: PlayerSnapshot?, at now: Date) {
        if Self.missing(in: snapshot) == nil {
            song = snapshot?.current
            missingSince = nil
        } else if song != nil {
            let since = missingSince ?? now
            let isOver = now.timeIntervalSince(since) >= Self.patience
            missingSince = isOver ? nil : since
            if isOver { song = nil }
        }
    }
}

/// One row of a song's menu (`player.js` menu()).
nonisolated struct TrackMenuItem: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    /// YouTube's name for the icon.
    let icon: String
    let on: Bool
}

/// `player.js` lyrics().
nonisolated struct Lyrics: Decodable, Equatable {
    let videoId: String
    let text: String
    let source: String
}

/// `player.js` comments().
nonisolated struct Comments: Decodable, Equatable {
    struct Comment: Decodable, Equatable, Identifiable {
        let id, author, avatar, text, time, likes: String
    }

    let videoId: String
    let count: Int
    let comments: [Comment]
}

/// Where playback is. Known at one moment and counted on from there.
nonisolated struct PlayerClock: Equatable {
    var position = 0.0
    var duration = 0.0
    var isPlaying = false
    /// False while it waits for data: the position stands still.
    var isMoving = false
    var at = Date.distantPast

    func position(at now: Date) -> Double {
        let counted = isMoving ? position + max(0, now.timeIntervalSince(at)) : position
        return duration > 0 ? min(counted, duration) : counted
    }
}
