import Foundation

/// Whether the user wants the native player to play, whatever the system and the page do to it.
///
/// When native takes the sound from the page, or another app takes it from both, commands nobody
/// pressed and interruptions nobody caused arrive too (docs/NATIVE_AUDIO.md §5.2). This tells them
/// from real ones. It only decides; `NativePlayback` acts. `scripts/tests/swift-checks` runs it on
/// the Mac.
nonisolated struct PlayIntent {
    /// Raw values are the page's media-session action names.
    enum Button: String {
        case play, pause, toggle
        case seek = "seekto", next = "nexttrack", previous = "previoustrack"
    }

    enum Source: String {
        /// `MPRemoteCommandCenter`: always a press.
        case app
        /// WebKit's media-button handlers. They say "play" or "pause" from what WebKit believes
        /// about the page, not from native's state, so either one just means a press.
        case page
        /// The page's player bar, which shows native's state: always a press, and means what it says.
        case bar
        /// The play button shown in the page.
        case tap

        /// Says play or pause from native's own state.
        fileprivate var isExact: Bool { self == .app || self == .bar }
    }

    enum Response: Equatable {
        /// Not a press.
        case ignored
        /// The same press, arriving a second way.
        case repeated
        case play, pause, seek, next, previous
    }

    enum Interruption: Equatable {
        /// Native's or the page's own doing; nothing has changed for the user.
        case causedByPage(playAgain: Bool)
        /// A call, Siri or another app.
        case paused(wasWanted: Bool)
    }

    /// How long after the sound changes hands commands and interruptions aren't trusted.
    private static let settling = 2.0
    private static let samePress = 0.5
    /// An interruption this soon before a press in the page was caused by that press.
    private static let causedByPress = 1.0

    private(set) var wantsPlaying = true
    private(set) var isInterrupted = false
    private var interruptedAt = Date.distantPast
    private var resumesAfterInterruption = false
    /// When native last took the sound from the page.
    private var tookSoundAt: Date
    private var lastPress: (source: Source, at: Date)?

    init(tookSoundAt now: Date) {
        tookSoundAt = now
    }

    mutating func press(_ button: Button, from source: Source, isPlaying: Bool, at now: Date) -> Response {
        if source == .page, button == .play || button == .pause,
           isInterrupted || now.timeIntervalSince(tookSoundAt) < Self.settling { return .ignored }
        if let last = lastPress, last.source != source, now.timeIntervalSince(last.at) < Self.samePress { return .repeated }
        lastPress = (source, now)
        switch button {
        case .seek: return .seek
        case .next: return .next
        case .previous: return .previous
        case .toggle: return want(!isPlaying)
        // The page may just have taken the sound for a moment, so `isPlaying` can't be used.
        case .play: return want(source.isExact || !wantsPlaying)
        case .pause: return want(!source.isExact && !wantsPlaying)
        }
    }

    /// The page's play button was pressed; the page has paused itself again.
    mutating func pressInPage(isPlaying: Bool, at now: Date) -> Response {
        if isInterrupted, now.timeIntervalSince(interruptedAt) < Self.causedByPress {
            // The page's start caused it, and it was reported first.
            wantsPlaying = resumesAfterInterruption
            resumesAfterInterruption = false
            isInterrupted = false
        }
        tookSoundAt = now
        return press(.play, from: .tap, isPlaying: isPlaying, at: now)
    }

    mutating func interruptionBegan(at now: Date) -> Interruption {
        if now.timeIntervalSince(tookSoundAt) < Self.settling { return .causedByPage(playAgain: wantsPlaying) }
        isInterrupted = true
        interruptedAt = now
        // Not whether it plays: AVPlayer may already have paused, and a user's pause must hold.
        resumesAfterInterruption = wantsPlaying
        wantsPlaying = false
        return .paused(wasWanted: resumesAfterInterruption)
    }

    /// True if native should play again.
    mutating func interruptionEnded(shouldResume: Bool, isPlaying: Bool) -> Bool {
        // Still wanted only if the page caused it and playing again didn't work.
        let resume = wantsPlaying ? !isPlaying : resumesAfterInterruption && shouldResume
        resumesAfterInterruption = false
        isInterrupted = false
        if resume { wantsPlaying = true }
        return resume
    }

    /// Another song was picked, or next or previous was pressed: it is meant to be heard.
    mutating func songPicked() {
        _ = want(true)
    }

    mutating func queueEnded() {
        _ = want(false)
    }

    /// Headphones, Bluetooth or the car went away: never carry on through the speaker.
    mutating func outputLost() {
        _ = want(false)
    }

    private mutating func want(_ playing: Bool) -> Response {
        wantsPlaying = playing
        if playing { isInterrupted = false } else { resumesAfterInterruption = false }
        return playing ? .play : .pause
    }
}
