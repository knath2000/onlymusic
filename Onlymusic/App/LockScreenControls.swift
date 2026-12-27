import MediaPlayer
import UIKit

/// The lock screen and Control Center for one player: buttons, Now Playing and artwork. The web
/// player (`WebFallbackRemoteControl`) and the native one (`NativePlayback`) each have their own,
/// and only one is installed at a time.
///
/// Never touches the audio session: changing it during the lock transition causes an audible gap.
@MainActor
final class LockScreenControls {
    struct NowPlaying {
        var track: String
        var title: String
        var artist: String
        var duration: Double
        var elapsed: Double
        /// 0 while no sound comes out.
        var rate: Double
        var defaultRate = 1.0
        var isPlaying: Bool

        fileprivate func differs(from other: NowPlaying) -> Bool {
            track != other.track || title != other.title || artist != other.artist
                || isPlaying != other.isPlaying || rate != other.rate || defaultRate != other.defaultRate
                || duration.rounded() != other.duration.rounded()
        }

        fileprivate func advanced(by seconds: Double) -> NowPlaying {
            var copy = self
            copy.elapsed += seconds * rate
            return copy
        }
    }

    private static let artworkRetries = 3

    private let targets: RemoteCommandTargets
    private let log: (String, LogLevel) -> Void
    /// What the system was last told.
    private var published: (info: NowPlaying, at: Date)?
    private var loggedKey: String?

    private var artwork: MPMediaItemArtwork?
    private var artworkKey: String?
    private var artworkTask: Task<Void, Never>?

    init(_ handlers: RemoteCommandTargets.Handlers, log: @escaping (String, LogLevel) -> Void) {
        targets = RemoteCommandTargets(handlers)
        self.log = log
    }

    /// The system was last told that sound is playing.
    var showsPlaying: Bool { published.map { $0.info.rate > 0 } ?? false }

    func install() {
        targets.install()
    }

    /// Takes the buttons back: WebKit can remove or replace them.
    func reassertButtons() {
        targets.refresh()
    }

    /// Removes the buttons and clears Now Playing.
    func remove() {
        targets.remove()
        clearArtwork()
        loggedKey = nil
        guard published != nil else { return }
        published = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        log("now playing: cleared", .info)
    }

    /// Publishes only a real change, or a position more than 1.5 s off what the system shows.
    func update(_ info: NowPlaying) {
        if let published, !info.differs(from: published.info),
           abs(info.elapsed - current(published).elapsed) <= 1.5 { return }
        publish(info)
    }

    /// Always publishes: WebKit can take Now Playing away.
    func publish(_ info: NowPlaying) {
        published = (info, Date())
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: info.title.isEmpty ? "Onlymusic" : info.title,
            MPMediaItemPropertyPlaybackDuration: info.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: info.rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: info.defaultRate
        ]
        if !info.artist.isEmpty { values[MPMediaItemPropertyArtist] = info.artist }
        if let artwork { values[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = values
        MPNowPlayingInfoCenter.default().playbackState = info.isPlaying ? .playing : .paused
        logPublished(info)
    }

    /// Artwork belongs to one track: cleared when that or the address changes, and loaded with up
    /// to 3 retries. Call it as often as needed.
    func setArtwork(_ address: String, track: String) {
        let key = "\(track)|\(address)"
        guard key != artworkKey else { return }
        clearArtwork()
        artworkKey = key
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        artworkTask = Task { [weak self] in
            for attempt in 1...(Self.artworkRetries + 1) {
                do {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    guard let self, !Task.isCancelled else { return }
                    guard let image = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                    self.show(image)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.log("artwork: load failed (\(error.localizedDescription))", .warn)
                }
                guard attempt <= Self.artworkRetries else { return }
                do { try await Task.sleep(for: .seconds(attempt * 2)) } catch { return }
            }
        }
    }

    private func show(_ image: UIImage) {
        // The system asks for the image on its own queue.
        artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        log("artwork: loaded (\(Int(image.size.width))x\(Int(image.size.height)))", .info)
        if let published { publish(current(published)) }
    }

    private func clearArtwork() {
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkKey = nil
    }

    /// What the system shows now, having counted on from what it was told.
    private func current(_ published: (info: NowPlaying, at: Date)) -> NowPlaying {
        published.info.advanced(by: Date().timeIntervalSince(published.at))
    }

    private func logPublished(_ info: NowPlaying) {
        let key = "\(info.isPlaying)|\(info.title)|\(info.artist)|\(info.defaultRate)|\(artwork != nil)"
        guard key != loggedKey else { return }
        loggedKey = key
        log("now playing: published title=\"\(info.title.prefix(48))\" artist=\"\(info.artist.prefix(32))\" " +
            "state=\(info.isPlaying ? "playing" : "paused") duration=\(String(format: "%.1f", info.duration)) " +
            "elapsed=\(String(format: "%.2f", info.elapsed)) rate=\(String(format: "%.2f", info.defaultRate)) " +
            "artwork=\(artwork != nil ? 1 : 0) session=\(PlaybackAudioSession.statusText())", .info)
    }
}
