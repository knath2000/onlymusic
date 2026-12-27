import AVFoundation

/// Everything that belongs to one natively played track, from the moment native has the sound.
/// `NativePlayback` drops it when the track is over; async work holds it weakly or compares it
/// with the current one, so nothing from an old track can touch a new one.
@MainActor
final class NativeSession {
    let track: LoadedTrack
    let player: AVPlayer
    let item: AVPlayerItem
    var intent = PlayIntent(tookSoundAt: Date())
    /// For this track only.
    let notifications = NotificationObservers()
    var observations: [NSKeyValueObservation] = []
    var tickTask: Task<Void, Never>?
    var pausedAt = Date.distantPast
    private var seekTarget: Double?
    private var isSeeking = false

    init(track: LoadedTrack, player: AVPlayer, item: AVPlayerItem) {
        self.track = track
        self.player = player
        self.item = item
    }

    var videoId: String { track.page.videoId }
    /// Also true while it waits for data.
    var isPlaying: Bool { player.timeControlStatus != .paused }
    /// During a seek this is where it is going, so nothing shows the old position again.
    var position: Double { seekTarget ?? Self.seconds(player.currentTime()) }
    var duration: Double { Self.seconds(item.duration) }

    var nowPlaying: LockScreenControls.NowPlaying {
        .init(track: videoId, title: track.title, artist: track.artist, duration: duration, elapsed: position,
              rate: player.timeControlStatus == .playing ? 1 : 0, isPlaying: isPlaying)
    }

    func play() {
        PlaybackAudioSession.activate()
        player.play()
    }

    /// One seek at a time: positions asked for meanwhile (a drag) replace each other, and the last
    /// one is reached.
    func seek(to position: Double) async {
        guard position.isFinite else { return }
        let end = duration > 0 ? duration : .infinity
        seekTarget = max(0, min(position, end))
        guard !isSeeking else { return }
        isSeeking = true
        while let target = seekTarget {
            _ = await player.seek(to: CMTime(playbackSeconds: target))
            if seekTarget == target { seekTarget = nil }
        }
        isSeeking = false
    }

    func end() {
        tickTask?.cancel()
        observations = []
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private static func seconds(_ time: CMTime) -> Double {
        time.seconds.isFinite ? max(0, time.seconds) : 0
    }
}

extension CMTime {
    /// Never before the start.
    init(playbackSeconds seconds: Double) {
        self.init(seconds: max(0, seconds), preferredTimescale: 600)
    }
}
