import Foundation

func checkPlayerSnapshot() {
    let song = #"{"key":"q0:one","videoId":"one","title":"A \"b\"","artist":"C","subtitle":"C • D","length":"3:34","artwork":"","hasVideo":false}"#
    func json(repeat mode: String = "ALL", current: String = "q0:one", bar: String = "null") -> String {
        """
        {"ready":true,"signedIn":true,"currentKey":"\(current)","items":[\(song)],"upcoming":[],"context":"A Mix",
         "autoplay":true,"shuffle":false,"repeat":"\(mode)","chips":[{"title":"All","selected":true}],"like":"LIKE",
         "hasLyrics":true,"hasComments":false,"playerOpen":true,"playerVisible":true,"bar":\(bar)}
        """
    }
    let snapshot = PlayerSnapshot(json: json(bar: #"{"x":0,"y":714,"width":402,"height":64}"#))
    expect(snapshot?.current?.title == "A \"b\"" && snapshot?.repeat == .all && snapshot?.like == .like, "snapshot read")
    expect(snapshot?.bar == .init(x: 0, y: 714, width: 402, height: 64), "player bar frame")
    expect(PlayerSnapshot(json: json(current: "")).map { $0.current == nil } == true, "nothing playing")
    expect(PlayerSnapshot(json: #"{"ready":false}"#) == nil, "page not readable")
    expect(PlayerSnapshot(json: "") == nil && PlayerSnapshot(json: #"{"ready":true}"#) == nil, "broken snapshots")
    expect(PlayerSnapshot(json: json(repeat: "NEW")) == nil, "an unknown setting falls back to the web player")

    let start = Date(timeIntervalSince1970: 1000)
    var clock = PlayerClock(position: 10, duration: 12, isPlaying: true, isMoving: true, at: start)
    expect(clock.position(at: start.addingTimeInterval(1)) == 11, "clock counts on")
    expect(clock.position(at: start.addingTimeInterval(9)) == 12, "clock stops at the end")
    expect(clock.position(at: start.addingTimeInterval(-5)) == 10, "clock never runs back")
    clock.isMoving = false
    expect(clock.position(at: start.addingTimeInterval(9)) == 10, "clock stands still while waiting")
}
