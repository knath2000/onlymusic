import AVFoundation

/// Native having the sound, from taking it until giving it back, across songs. `NativePlayback` drops
/// it then; async work holds it weakly or compares it with the current one, and compares `changes`
/// for work that belongs to one song.
@MainActor
final class NativeSession {
    /// The next song, found while the current one plays.
    final class Preparation {
        let song: PlayerSnapshot.Song
        let task: Task<NativeStream.Answer, Never>
        /// In the player, after the current one.
        var item: AVPlayerItem?

        init(song: PlayerSnapshot.Song, task: Task<NativeStream.Answer, Never>) {
            self.song = song
            self.task = task
        }
    }

    let player = AVQueuePlayer()
    var queue: NativeQueue
    /// The song the page stays on.
    let pageVideoId: String
    var intent = PlayIntent(tookSoundAt: Date())
    let notifications = NotificationObservers()
    /// For the current item only.
    var itemNotifications = NotificationObservers()
    var itemObservation: NSKeyValueObservation?
    var playerObservation: NSKeyValueObservation?
    var tickTask: Task<Void, Never>?
    var pausedAt = Date.distantPast
    /// Goes up with every song change.
    var changes = 0
    var preparation: Preparation?
    /// `nil` while the current song's stream is being found.
    private(set) var item: AVPlayerItem?
    private var seekTarget: Double?
    private var isSeeking = false

    init(queue: NativeQueue, pageVideoId: String) {
        self.queue = queue
        self.pageVideoId = pageVideoId
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .none
    }

    var song: PlayerSnapshot.Song { queue.current }
    /// Also true while it waits for data or for the song's stream.
    var isPlaying: Bool { item == nil ? intent.wantsPlaying : player.timeControlStatus != .paused }
    var isMoving: Bool { isOnItem && player.timeControlStatus == .playing }
    /// The player can still be on the last song for a moment after a change.
    private var isOnItem: Bool { item != nil && player.currentItem === item }
    /// During a seek this is where it is going, so nothing shows the old position again.
    var position: Double { seekTarget ?? (isOnItem ? Self.seconds(player.currentTime()) : 0) }
    var duration: Double { item.map { Self.seconds($0.duration) } ?? 0 }

    var nowPlaying: LockScreenControls.NowPlaying {
        .init(track: song.videoId, title: song.title, artist: song.artist, duration: duration, elapsed: position,
              rate: isMoving ? 1 : 0, isPlaying: isPlaying)
    }

    func play() {
        PlaybackAudioSession.activate()
        player.play()
    }

    // MARK: Items

    /// `item` is the current song's; it is in the player, or is put there.
    func setItem(_ item: AVPlayerItem) {
        self.item = item
        if !player.items().contains(item) { player.insert(item, after: nil) }
    }

    /// Without a next song the current one stays at its end. Only once the player is on it: at a
    /// song's end it can still be about to advance.
    func holdAtEnd() {
        if isOnItem, preparation?.item == nil { player.actionAtItemEnd = .none }
    }

    /// The current song has no stream yet: silence.
    func clearItem() {
        item = nil
        seekTarget = nil
        player.pause()
        player.removeAllItems()
        player.actionAtItemEnd = .none
    }

    /// The song has changed; a seek in the last one is over.
    func forgetSeek() { seekTarget = nil }

    func queueUp(_ item: AVPlayerItem) {
        player.insert(item, after: nil)
        player.actionAtItemEnd = .advance
    }

    func dropPreparation() {
        guard let old = preparation else { return }
        preparation = nil
        old.task.cancel()
        player.actionAtItemEnd = .none
        if let item = old.item { player.remove(item) }
    }

    /// One seek at a time: positions asked for meanwhile (a drag) replace each other, and the last
    /// one is reached.
    func seek(to position: Double) async {
        guard position.isFinite, item != nil else { return }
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
        dropPreparation()
        itemObservation = nil
        playerObservation = nil
        clearItem()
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
