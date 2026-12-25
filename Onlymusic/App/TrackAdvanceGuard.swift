import UIKit

/// Covers the gap between tracks while locked. When a track is about to end or is buffering it
/// holds a short background task until audio advances again. If nothing moves for 5 s it calls
/// `play()` once, then `next()` once, then gives up. It does nothing unless background.js says
/// audio is meant to be running, so a user pause, lost output or interruption stops it.
@MainActor
final class TrackAdvanceGuard {
    struct State {
        let intent: Bool
        let playing: Bool
        let buffering: Bool
        let ended: Bool
        let endOfQueue: Bool
        let videoId: String
        let elapsed: Double
        let duration: Double
    }

    private static let nearEndSeconds = 6.0
    private static let stuckSeconds = 5.0

    private let play: () -> Void
    private let next: () -> Void
    private let log: (String) -> Void

    private var task: UIBackgroundTaskIdentifier = .invalid
    private var last: State?
    private var stuckSince: Date?
    private var stage = 0

    init(play: @escaping () -> Void, next: @escaping () -> Void, log: @escaping (String) -> Void) {
        self.play = play
        self.next = next
        self.log = log
    }

    func reset() {
        stuckSince = nil
        stage = 0
        last = nil
        end()
    }

    func update(_ state: State) {
        guard state.intent, !(state.ended && state.endOfQueue) else {
            reset()
            return
        }
        let advancing = state.playing && !state.buffering && last.map {
            $0.videoId != state.videoId || state.elapsed > $0.elapsed + 0.2
        } ?? state.playing
        last = state

        if advancing {
            stuckSince = nil
            stage = 0
            if state.duration > 0, state.duration - state.elapsed < Self.nearEndSeconds {
                begin()
            } else {
                end()
            }
            return
        }
        guard stage < 3 else { return }
        begin()
        let since = stuckSince ?? Date()
        stuckSince = since
        guard Date().timeIntervalSince(since) >= Self.stuckSeconds else { return }
        stuckSince = Date()
        stage += 1
        // play() on an ended track would repeat it, so go straight to the next one.
        if stage == 1, state.ended { stage = 2 }
        switch stage {
        case 1:
            log("track guard: stuck, play()")
            play()
        case 2:
            log("track guard: stuck, next()")
            next()
        default:
            log("track guard: still stuck, giving up")
            end()
        }
    }

    private func begin() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Onlymusic.NextTrack") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    private func end() {
        guard task != .invalid else { return }
        let ending = task
        task = .invalid
        UIApplication.shared.endBackgroundTask(ending)
    }
}
