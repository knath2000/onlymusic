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
    let currentKey: String
    let items: [Song]
    /// What autoplay adds after the queue.
    let upcoming: [Song]
    /// Where the queue comes from, such as "Right Foot Creep Mix".
    let context: String
    let autoplay: Bool
    let shuffle: Bool
    let `repeat`: Repeat
    let chips: [Chip]
    let like: Like
    let hasLyrics: Bool
    let hasComments: Bool
    /// The page's own player is open, not just its mini bar.
    let playerOpen: Bool
    /// The page shows a player at all.
    let playerVisible: Bool
    /// The page's mini player bar.
    let bar: Frame?

    var current: Song? { items.first { $0.key == currentKey } }

    /// `nil` if the page couldn't be read: the web player is shown then.
    init?(json: String) {
        struct Ready: Decodable { let ready: Bool }
        let data = Data(json.utf8)
        guard (try? JSONDecoder().decode(Ready.self, from: data))?.ready == true,
              let decoded = try? JSONDecoder().decode(PlayerSnapshot.self, from: data) else { return nil }
        self = decoded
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
