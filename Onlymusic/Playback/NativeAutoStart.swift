import Foundation

/// Whether native should take the sound from the web player now. Only decides; `NativePlayback` acts.
/// `scripts/tests/swift-checks` runs it on the Mac.
nonisolated struct NativeAutoStart {
    private static let steady = 1.0
    private static let refusalLimit = 3
    private static let pause = 15 * 60.0

    /// The user's choice in the diagnostics sheet.
    private(set) var isChosen: Bool
    /// Set after too many refusals in a row.
    private(set) var pausedUntil: Date?
    private var refusals = 0
    /// The web player plays this one.
    private var failedSong: String?
    private var steadySince: (videoId: String, elapsed: Double, at: Date)?

    init(isChosen: Bool) {
        self.isChosen = isChosen
    }

    /// Call it about once a second while the web player has the sound.
    mutating func shouldStart(_ web: WebNowPlaying, appIsOpen: Bool, at now: Date) -> Bool {
        if failedSong != web.videoId { failedSong = nil }
        guard isChosen, appIsOpen, web.playing, !web.buffering, !web.ended, web.ad != true, !web.videoId.isEmpty,
              failedSong == nil, pausedUntil.map({ now >= $0 }) ?? true else {
            steadySince = nil
            return false
        }
        guard let since = steadySince, since.videoId == web.videoId, web.elapsed >= since.elapsed else {
            steadySince = (web.videoId, web.elapsed, now)
            return false
        }
        guard now.timeIntervalSince(since.at) >= Self.steady, web.elapsed - since.elapsed >= Self.steady / 2 else { return false }
        steadySince = nil
        return true
    }

    mutating func choose(_ native: Bool) {
        self = NativeAutoStart(isChosen: native)
    }

    /// A song plays natively.
    mutating func succeeded() {
        refusals = 0
        pausedUntil = nil
    }

    /// This song can't be played natively now, for whatever reason.
    mutating func failed(_ videoId: String) {
        failedSong = videoId
    }

    /// YouTube refused the stream.
    mutating func refused(_ videoId: String, at now: Date) {
        failed(videoId)
        refusals += 1
        guard refusals >= Self.refusalLimit else { return }
        refusals = 0
        pausedUntil = now.addingTimeInterval(Self.pause)
    }
}
