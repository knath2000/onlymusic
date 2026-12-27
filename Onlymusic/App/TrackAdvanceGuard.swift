import Foundation

/// Covers the gap between tracks while locked. When a track is about to end or is buffering the
/// app must stay awake until audio advances again. If nothing moves for 5 s it asks for `play`
/// once, then `next` once, then gives up. It asks for nothing unless background.js says audio is
/// meant to be running, so a user pause, lost output or interruption stops it.
///
/// Only decides; `WebFallbackRemoteControl` acts on it. `scripts/tests/swift-checks` runs it on
/// the Mac.
nonisolated struct TrackAdvanceGuard {
    enum Action { case none, play, next, giveUp }

    struct Decision: Equatable {
        var action = Action.none
        var stayAwake: Bool
    }

    private enum Stage { case watching, played, skipped, gaveUp }

    private static let nearEndSeconds = 6.0
    private static let stuckSeconds = 5.0

    private var last: WebNowPlaying?
    private var stuckSince: Date?
    private var stage = Stage.watching

    mutating func update(_ state: WebNowPlaying, at now: Date) -> Decision {
        guard state.intent, !(state.ended && state.endOfQueue) else {
            self = TrackAdvanceGuard()
            return Decision(stayAwake: false)
        }
        let moved = last.map { $0.videoId != state.videoId || state.elapsed > $0.elapsed + 0.2 } ?? true
        last = state

        if state.playing, !state.buffering, moved {
            stuckSince = nil
            stage = .watching
            return Decision(stayAwake: state.duration > 0 && state.duration - state.elapsed < Self.nearEndSeconds)
        }
        guard stage != .gaveUp else { return Decision(stayAwake: false) }
        let since = stuckSince ?? now
        stuckSince = since
        guard now.timeIntervalSince(since) >= Self.stuckSeconds else { return Decision(stayAwake: true) }
        stuckSince = now
        switch stage {
        case .watching where !state.ended:
            stage = .played
            return Decision(action: .play, stayAwake: true)
        case .watching, .played:
            // play() on an ended track would repeat it, so that goes straight to the next one.
            stage = .skipped
            return Decision(action: .next, stayAwake: true)
        case .skipped, .gaveUp:
            stage = .gaveUp
            return Decision(action: .giveUp, stayAwake: false)
        }
    }
}
