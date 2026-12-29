import Foundation

/// One call to a function an injected script put on `window` (docs/USERSCRIPTS.md §2 and §3).
/// Arguments are encoded, so any text is safe to pass. No UIKit or WebKit, so
/// `scripts/tests/swift-checks` runs it on the Mac.
nonisolated struct PageCall: Equatable {
    enum Script: String {
        case background = "__onlymusicBg"
        case music = "__onlymusic"
        case player = "__onlymusicPlayer"
    }

    enum Argument: Equatable {
        case text(String)
        /// Becomes `null` if it isn't finite.
        case number(Double)
        case integer(Int)
        case flag(Bool)
        case null

        fileprivate var source: String {
            switch self {
            case let .text(text):
                guard let data = try? JSONEncoder().encode(text) else { return "null" }
                return String(decoding: data, as: UTF8.self)
            case let .number(number): return number.isFinite ? String(number) : "null"
            case let .integer(integer): return String(integer)
            case let .flag(flag): return flag ? "true" : "false"
            case .null: return "null"
            }
        }
    }

    let script: Script
    let function: String
    let arguments: [Argument]

    private init(_ script: Script, _ function: String, _ arguments: Argument...) {
        self.script = script
        self.function = function
        self.arguments = arguments
    }

    /// `null` if the script or the function is missing, or if it throws. Never `undefined`.
    var source: String {
        let list = arguments.map(\.source).joined(separator: ",")
        return "(function(){try{var o=window.\(script.rawValue);if(!o||!o.\(function))return null;" +
            "var r=o.\(function)(\(list));return r===undefined?null:r;}catch(e){return null;}})()"
    }
}

// MARK: background.js

nonisolated extension PageCall {
    static let leaveForeground = PageCall(.background, "leaveForeground")
    static let enterForeground = PageCall(.background, "enterForeground")
    static let resume = PageCall(.background, "resume")
    static let isPlaying = PageCall(.background, "isPlaying")
    static let hasTrack = PageCall(.background, "hasTrack")
    static let shouldBePlaying = PageCall(.background, "shouldBePlaying")
    static let outputLost = PageCall(.background, "outputLost")
    static let resumeAfterInterruption = PageCall(.background, "resumeAfterInterruption")
    static let remotePlay = PageCall(.background, "remotePlay")
    static let remotePause = PageCall(.background, "remotePause")
    static let remoteToggle = PageCall(.background, "remoteToggle")

    /// Beginning one answers whether playback should come back afterwards.
    static func setInterruptionActive(_ active: Bool) -> PageCall {
        PageCall(.background, "setInterruptionActive", .flag(active))
    }

    static func remoteSeek(_ seconds: Double) -> PageCall {
        PageCall(.background, "remoteSeek", .number(max(0, seconds)))
    }
}

// MARK: music.js

nonisolated extension PageCall {
    static let pause = PageCall(.music, "pause")
    static let currentTime = PageCall(.music, "currentTime")
    static let next = PageCall(.music, "remoteNext")
    static let previous = PageCall(.music, "remotePrevious")
    /// JSON for `WebNowPlaying`.
    static let nowPlaying = PageCall(.music, "nowPlaying")
    /// JSON for `LoadedTrack`.
    static let loadedTrack = PageCall(.music, "loadedTrack")

    static func restore(videoId: String, time: Double, playing: Bool) -> PageCall {
        PageCall(.music, "restore", .text(videoId), .number(max(0, time)), .flag(playing))
    }

    /// JSON `{ time, artwork }`, "wait", or "" if the page can't hand over.
    static func yieldToNative(videoId: String) -> PageCall {
        PageCall(.music, "yieldToNative", .text(videoId))
    }

    /// Answers whether the page's player bar shows it.
    static func updateNative(playing: Bool, time: Double) -> PageCall {
        PageCall(.music, "updateNative", .flag(playing), .number(max(0, time)))
    }

    /// Without a `time` the page keeps its own position.
    static func resumeFromNative(videoId: String, time: Double?, playing: Bool) -> PageCall {
        PageCall(.music, "resumeFromNative", .text(videoId), time.map(Argument.number) ?? .null, .flag(playing))
    }

    /// For a song the page may not have loaded.
    static func takeSong(key: String, videoId: String, time: Double, playing: Bool) -> PageCall {
        PageCall(.music, "takeSong", .text(key), .text(videoId), .number(max(0, time)), .flag(playing))
    }

    /// Answers the page's own song.
    static let holdForNative = PageCall(.music, "holdForNative")

    static func skipFromNative(forward: Bool) -> PageCall {
        PageCall(.music, "skipFromNative", .flag(forward))
    }
}

// MARK: player.js

nonisolated extension PageCall {
    /// JSON for `PlayerSnapshot`.
    static let snapshot = PageCall(.player, "snapshot")
    static let toggleShuffle = PageCall(.player, "toggleShuffle")
    static let cycleRepeat = PageCall(.player, "cycleRepeat")
    static let toggleAutoplay = PageCall(.player, "toggleAutoplay")
    static let closePlayer = PageCall(.player, "closePlayer")
    static let saveQueue = PageCall(.player, "saveQueue")
    /// For the current song. Pressing the one that is on turns it off.
    static func like(_ videoId: String) -> PageCall { PageCall(.player, "like", .text(videoId)) }
    static func dislike(_ videoId: String) -> PageCall { PageCall(.player, "dislike", .text(videoId)) }
    /// The web player is about to go on.
    static let takeBack = PageCall(.player, "takeBack")
    /// Native's song, while the page stays on another. "" ends it.
    static func follow(_ videoId: String) -> PageCall { PageCall(.player, "follow", .text(videoId)) }
    /// JSON for `Lyrics` and `Comments`, later: only for `PagePlayer.load`.
    static let lyrics = PageCall(.player, "lyrics")
    static let comments = PageCall(.player, "comments")

    /// Hides the page's own player while the native one is shown.
    static func showNative(_ shown: Bool) -> PageCall { PageCall(.player, "showNative", .flag(shown)) }
    static func playSong(key: String) -> PageCall { PageCall(.player, "play", .text(key)) }
    static func selectChip(_ index: Int) -> PageCall { PageCall(.player, "selectChip", .integer(index)) }

    static func moveSong(key: String, to index: Int) -> PageCall {
        PageCall(.player, "move", .text(key), .integer(index))
    }

    /// JSON for `[TrackMenuItem]`.
    static func menu(key: String) -> PageCall { PageCall(.player, "menu", .text(key)) }

    static func runMenu(key: String, item: String) -> PageCall {
        PageCall(.player, "runMenu", .text(key), .text(item))
    }
}

// MARK: Answers

/// `music.js` nowPlaying(): the page's track and clock.
nonisolated struct WebNowPlaying: Decodable {
    let videoId: String
    let title: String
    let artist: String
    let artwork: String
    let duration: Double
    let elapsed: Double
    let rate: Double
    let playing: Bool
    let buffering: Bool
    let ended: Bool
    let endOfQueue: Bool
    /// background.js says background audio is meant to be running.
    let intent: Bool
    var ad: Bool?
}

/// `music.js` loadedTrack().
nonisolated struct LoadedTrack: Decodable {
    let page: StreamProbe.Page
    let title: String
    let artist: String
}
