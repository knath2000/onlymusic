import AVFoundation

/// A song's stream as AVPlayer takes it. One request, no retries, no way around a refusal.
enum NativeStream {
    enum Answer {
        case ready(AVPlayerItem)
        /// `refused`: YouTube said no, rather than the connection.
        case failed(String, refused: Bool)
    }

    /// `forced`: fails, for testing.
    static func open(_ videoId: String, forced: Bool = false) async -> (answer: Answer, summary: String) {
        if forced { return (.failed("Forced for testing.", refused: false), "forced") }
        let (app, address) = await MusicStreamResolver.resolve(videoId: videoId)
        let answer: Answer
        if app.outcome == .error {
            answer = .failed("YouTube couldn't be reached.", refused: false)
        } else if app.outcome != .ok {
            answer = .failed("YouTube refused the stream (\(app.outcome.rawValue)).", refused: true)
        } else if app.ads {
            answer = .failed("The stream came with ads.", refused: false)
        } else if let address {
            answer = .ready(AVPlayerItem(url: address))
        } else {
            answer = .failed("There is no separate audio stream.", refused: false)
        }
        return (answer, app.summary)
    }
}
