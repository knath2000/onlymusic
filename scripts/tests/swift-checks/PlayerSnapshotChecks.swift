import Foundation

func checkPlayerSnapshot() {
    let song = #"{"key":"q0:one","videoId":"one","title":"A \"b\"","artist":"C","subtitle":"C • D","length":"3:34","artwork":"","hasVideo":false}"#
    func json(repeat mode: String = "ALL", current: String = "q0:one", bar: String = "null", visible: Bool = true,
              loaded: String = "null") -> String {
        """
        {"ready":true,"signedIn":true,"currentKey":"\(current)","items":[\(song)],"upcoming":[],"context":"A Mix",
         "autoplay":true,"shuffle":false,"repeat":"\(mode)","chips":[{"title":"All","selected":true}],"like":"LIKE","about":"one",
         "hasLyrics":true,"hasComments":false,"playerOpen":true,"playerVisible":\(visible),"bar":\(bar),
         "loaded":\(loaded),"position":3}
        """
    }
    let snapshot = PlayerSnapshot(json: json(bar: #"{"x":0,"y":714,"width":402,"height":64}"#))
    expect(snapshot?.current?.title == "A \"b\"" && snapshot?.repeat == .all && snapshot?.like == .like, "snapshot read")
    expect(snapshot?.bar == .init(x: 0, y: 714, width: 402, height: 64), "player bar frame")
    expect(PlayerSnapshot(json: json(current: "")).map { $0.current == nil } == true, "nothing playing")
    expect(PlayerSnapshot(json: #"{"ready":false}"#) == nil, "page not readable")
    expect(PlayerSnapshot(json: "") == nil && PlayerSnapshot(json: #"{"ready":true}"#) == nil, "broken snapshots")
    expect(PlayerSnapshot(json: json(repeat: "NEW")) == nil, "an unknown setting falls back to the web player")
    let loaded = song.replacingOccurrences(of: "q0:one", with: "p0:new")
    expect(PlayerSnapshot(json: json(current: "p0:new", loaded: loaded))?.current?.key == "p0:new", "a song without a row")

    let start = Date(timeIntervalSince1970: 1000)
    let playing = PlayerSnapshot(json: json()), nothing = PlayerSnapshot(json: json(current: ""))
    let hidden = PlayerSnapshot(json: json(visible: false))
    expect(PlayerPresence.missing(in: nil) == .unreadable && PlayerPresence.missing(in: nothing) == .noSong
           && PlayerPresence.missing(in: hidden) == .notVisible && PlayerPresence.missing(in: playing) == nil, "why the player is hidden")
    var presence = PlayerPresence()
    presence.update(nothing, at: start)
    expect(presence.song == nil && !presence.isWaiting, "nothing to show: the web player stays")
    presence.update(playing, at: start)
    expect(presence.song?.videoId == "one", "a song brings the player at once")
    for gap in [nothing, hidden, nil] {
        presence.update(gap, at: start.addingTimeInterval(1))
        presence.update(gap, at: start.addingTimeInterval(3.9))
        expect(presence.song != nil && presence.isWaiting, "a short gap keeps the last song")
        presence.update(playing, at: start.addingTimeInterval(4))
        expect(presence.song != nil && !presence.isWaiting, "back again")
    }
    presence.update(nothing, at: start.addingTimeInterval(10))
    presence.update(hidden, at: start.addingTimeInterval(13))
    expect(presence.song == nil && !presence.isWaiting, "really gone")

    var clock = PlayerClock(position: 10, duration: 12, isPlaying: true, isMoving: true, at: start)
    expect(clock.position(at: start.addingTimeInterval(1)) == 11, "clock counts on")
    expect(clock.position(at: start.addingTimeInterval(9)) == 12, "clock stops at the end")
    expect(clock.position(at: start.addingTimeInterval(-5)) == 10, "clock never runs back")
    clock.isMoving = false
    expect(clock.position(at: start.addingTimeInterval(9)) == 10, "clock stands still while waiting")
}
