import Foundation

/// Typed page → native bridge payloads. Spec: docs/ARCHITECTURE.md §5.
///
/// Every message arrives on the `onlymusic` script-message channel as a dictionary with a
/// `type` string. Unknown types decode to `.unknown` so newer scripts never crash an
/// older shell.
enum BridgeMessage: Equatable {
    case scriptInstalled(script: String, version: String)
    case log(script: String, level: LogLevel, message: String)
    case navigation(url: String)
    case player(PlayerEvent)
    case stats(ScriptStats)
    /// The page started playing while native had the sound.
    case pagePlaying(videoId: String, untouched: Bool)
    /// A media button, or the page's player bar (`fromBar`), was used while native had the sound.
    case nativeCommand(action: String, time: Double, fromBar: Bool)
    /// What the native player shows; `nil` if the page couldn't be read.
    case playerSnapshot(PlayerSnapshot?)
    case unknown(type: String)

    init?(body: Any) {
        guard let dictionary = body as? [String: Any],
              let type = dictionary["type"] as? String else { return nil }
        self.init(type: type, dictionary: dictionary)
    }

    init(type: String, dictionary: [String: Any]) {
        switch type {
        case "scriptInstalled":
            self = .scriptInstalled(
                script: dictionary["script"] as? String ?? "unknown",
                version: dictionary["version"] as? String ?? "?"
            )
        case "log":
            self = .log(
                script: dictionary["script"] as? String ?? "unknown",
                level: LogLevel(scriptLevel: dictionary["level"] as? String),
                message: dictionary["message"] as? String ?? ""
            )
        case "navigation":
            self = .navigation(url: dictionary["url"] as? String ?? "")
        case "player":
            self = .player(PlayerEvent(dictionary: dictionary))
        case "stats":
            self = .stats(ScriptStats(dictionary: dictionary))
        case "nativeCommand":
            self = .nativeCommand(
                action: dictionary["action"] as? String ?? "",
                time: (dictionary["time"] as? NSNumber)?.doubleValue ?? 0,
                fromBar: (dictionary["bar"] as? NSNumber)?.boolValue ?? false
            )
        case "pagePlaying":
            self = .pagePlaying(
                videoId: dictionary["videoId"] as? String ?? "",
                untouched: (dictionary["untouched"] as? NSNumber)?.boolValue ?? false
            )
        case "playerSnapshot":
            self = .playerSnapshot(PlayerSnapshot(json: dictionary["snapshot"] as? String ?? ""))
        default:
            self = .unknown(type: type)
        }
    }
}

/// A playback event reported by an injected script (`music.js`).
struct PlayerEvent: Equatable {
    var event: String
    var videoId: String?
    var playing: Bool
    var title: String?
    var artist: String?
    var currentTime: Double?
    var duration: Double?
    var rate: Double?

    init(dictionary: [String: Any]) {
        event = dictionary["event"] as? String ?? "unknown"
        videoId = dictionary["videoId"] as? String
        playing = (dictionary["playing"] as? NSNumber)?.boolValue ?? false
        title = dictionary["title"] as? String
        artist = dictionary["artist"] as? String
        currentTime = (dictionary["currentTime"] as? NSNumber)?.doubleValue
        duration = (dictionary["duration"] as? NSNumber)?.doubleValue
        rate = (dictionary["rate"] as? NSNumber)?.doubleValue
    }
}

/// Counters reported by `adblock.js`.
struct ScriptStats: Equatable {
    var script: String
    var pruned: Int
    var blocked: Int
    var dismissed: Int
    var ssai: Bool

    init(dictionary: [String: Any]) {
        script = dictionary["script"] as? String ?? "unknown"
        pruned = (dictionary["pruned"] as? NSNumber)?.intValue ?? 0
        blocked = (dictionary["blocked"] as? NSNumber)?.intValue ?? 0
        dismissed = (dictionary["dismissed"] as? NSNumber)?.intValue ?? 0
        if let flag = dictionary["ssai"] as? NSNumber {
            ssai = flag.boolValue
        } else {
            ssai = dictionary["ssai"] as? Bool ?? false
        }
    }
}
