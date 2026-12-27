import Foundation

func checkTrackGuard() {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func state(_ elapsed: Double, id: String = "a", playing: Bool = true, buffering: Bool = false, ended: Bool = false,
               last: Bool = false, intent: Bool = true) -> WebNowPlaying {
        WebNowPlaying(videoId: id, title: "", artist: "", artwork: "", duration: 100, elapsed: elapsed, rate: 1,
                      playing: playing, buffering: buffering, ended: ended, endOfQueue: last, intent: intent)
    }
    typealias Decision = TrackAdvanceGuard.Decision
    /// One state a second; the last decision.
    func run(_ guarding: inout TrackAdvanceGuard, _ states: [WebNowPlaying], from second: Int) -> [Decision] {
        states.enumerated().map { guarding.update($1, at: start.addingTimeInterval(Double(second + $0))) }
    }

    var normal = TrackAdvanceGuard()
    expect(run(&normal, [state(10), state(11)], from: 0) == [.init(stayAwake: false), .init(stayAwake: false)], "mid-track")
    expect(normal.update(state(95), at: start) == .init(stayAwake: true), "awake near the end")
    expect(normal.update(state(0, id: "b"), at: start) == .init(stayAwake: false), "the next track started")

    var stuck = TrackAdvanceGuard()
    let frozen = Array(repeating: state(50, buffering: true), count: 21)
    let actions = run(&stuck, frozen, from: 0)
    expect(actions.enumerated().filter { $1.action != .none }.map(\.offset) == [5, 10, 15], "every 5 s")
    expect(actions.map(\.action).filter { $0 != .none } == [.play, .next, .giveUp], "play, next, give up")
    expect(actions[14].stayAwake && !actions[15].stayAwake && !actions[20].stayAwake, "sleeps after giving up")
    expect(stuck.update(state(51), at: start) == .init(stayAwake: false), "moves again")
    expect(run(&stuck, frozen, from: 100)[5].action == .play, "and starts over")

    var ended = TrackAdvanceGuard()
    let over = Array(repeating: state(100, playing: false, ended: true), count: 11)
    expect(run(&ended, over, from: 0).map(\.action).filter { $0 != .none } == [.next, .giveUp], "an ended track isn't repeated")

    var stopped = TrackAdvanceGuard()
    expect(run(&stopped, Array(repeating: state(50, playing: false, intent: false), count: 9), from: 0)
        .allSatisfy { $0 == .init(stayAwake: false) }, "a user pause is left alone")
    expect(run(&stopped, Array(repeating: state(100, playing: false, ended: true, last: true), count: 9), from: 20)
        .allSatisfy { $0 == .init(stayAwake: false) }, "so is the end of the queue")
}
