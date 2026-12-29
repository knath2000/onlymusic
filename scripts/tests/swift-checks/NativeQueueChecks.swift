import Foundation

/// A snapshot with made-up songs: `items` and `upcoming` are video IDs.
func snapshot(_ items: [String], upcoming: [String] = [], current: String = "", autoplay: Bool = true,
              repeat mode: String = "NONE") -> PlayerSnapshot {
    func songs(_ ids: [String], _ section: String) -> String {
        ids.enumerated().map {
            #"{"key":"\#(section)\#($0):\#($1)","videoId":"\#($1)","title":"\#($1)","artist":"","subtitle":"","length":"","artwork":"","hasVideo":false}"#
        }.joined(separator: ",")
    }
    return PlayerSnapshot(json: """
        {"ready":true,"signedIn":true,"currentKey":"\(current)","items":[\(songs(items, "q"))],"upcoming":[\(songs(upcoming, "a"))],
         "context":"","autoplay":\(autoplay),"shuffle":false,"repeat":"\(mode)","chips":[],"like":"LIKE","about":"\(current.split(separator: ":").last ?? "")",
         "hasLyrics":true,"hasComments":true,"playerOpen":false,"playerVisible":true,"bar":null,"loaded":null,"position":0}
        """)!
}

func checkNativeQueue() {
    let other = PlayerSnapshot.Song(key: "p0:x", videoId: "x", title: "x", artist: "", subtitle: "", length: "", artwork: "", hasVideo: false)
    func queue(_ snapshot: PlayerSnapshot) -> NativeQueue { NativeQueue(snapshot, playing: other) }
    func id(_ step: NativeQueue.Step) -> String {
        switch step {
        case let .song(song): song.videoId
        case .restart: "restart"
        case let .page(song): "page " + (song?.videoId ?? "-")
        case .stop: "stop"
        }
    }

    // In order, then autoplay's songs. The web player plays the last known one, to find more.
    var line = queue(snapshot(["a", "b"], upcoming: ["c", "d"], current: "q0:a"))
    expect(line.current.videoId == "a" && id(line.next(ended: true)) == "b", "the next song")
    expect(id(line.previous(position: 0)) == "restart", "nothing before the first")
    if case let .song(song) = line.next(ended: false) { line.move(to: song) }
    expect(id(line.next(ended: true)) == "c", "autoplay's songs follow")
    expect(id(line.previous(position: 2)) == "a" && id(line.previous(position: 3.5)) == "restart", "previous, or from the start")
    if case let .song(song) = line.next(ended: true) { line.move(to: song) }
    expect(id(line.next(ended: true)) == "page d", "the last known song is the page's")

    // The end
    let fixed = queue(snapshot(["a", "b"], upcoming: ["c"], current: "q1:b", autoplay: false))
    expect(id(fixed.next(ended: true)) == "stop" && id(fixed.next(ended: false)) == "stop", "no autoplay: the end")
    expect(id(queue(snapshot(["a", "b"], current: "q0:a", autoplay: false)).next(ended: true)) == "b", "without autoplay the last song is native's")
    expect(id(queue(snapshot(["a"], current: "q0:a")).next(ended: true)) == "page -", "nothing known yet: the page finds it")

    // Repeat
    let all = queue(snapshot(["a", "b"], upcoming: ["c"], current: "q1:b", repeat: "ALL"))
    expect(id(all.next(ended: true)) == "a", "repeat all starts again, without autoplay's songs")
    expect(id(queue(snapshot(["a", "b"], current: "q0:a", repeat: "ALL")).previous(position: 0)) == "b", "and goes back round")
    expect(id(queue(snapshot(["a"], current: "q0:a", repeat: "ALL")).next(ended: true)) == "restart", "a single song")
    let one = queue(snapshot(["a", "b", "c"], current: "q0:a", repeat: "ONE"))
    expect(id(one.next(ended: true)) == "restart" && id(one.next(ended: false)) == "b", "repeat one, unless next is pressed")

    // The queue changes under the current song
    var edited = queue(snapshot(["a", "b", "c", "d", "e"], current: "q1:b"))
    edited.update(snapshot(["b", "a", "d", "c", "e"], current: "q0:zzz"))
    expect(edited.current.key == "q0:b" && id(edited.next(ended: true)) == "a", "reordered: found again; the page's own place is ignored")
    edited.update(snapshot(["a", "d", "c", "e"]))
    expect(edited.current.videoId == "b" && id(edited.next(ended: true)) == "a", "removed: plays on, then what took its place")
    edited.update(snapshot(["a", "d", "c", "e", "f"]))
    expect(id(edited.next(ended: true)) == "a", "still so after another change")
    var twice = queue(snapshot(["a", "b", "a", "c", "d"], current: "q2:a"))
    twice.update(snapshot(["a", "b", "b", "a", "c", "d"]))
    expect(id(twice.next(ended: true)) == "c", "a song that is there twice: the nearest one")

    // The page has no rows for a moment
    var lone = queue(snapshot([]))
    expect(lone.current.videoId == "x" && id(lone.next(ended: true)) == "page -", "a song without a queue")
    lone.update(snapshot(["x", "y", "z"]))
    expect(id(lone.next(ended: true)) == "y", "until the queue is there")

    // What the screens show
    let page = snapshot(["a", "b"], upcoming: ["c"], current: "q0:a")
    let b = page.items[1], c = page.upcoming[0]
    expect(page.showing(nil) == page, "the page's own song")
    expect(page.showing(b).current == b && page.showing(c).current == c, "native's song wins")
    expect(!page.showing(b).hasLyrics && !page.showing(b).hasComments && page.showing(b).knownLike == nil,
           "the page's like, lyrics and comments are for another song")
    expect(page.showing(page.items[0]).hasLyrics && page.showing(page.items[0]).knownLike == .like, "unless it is the same one")
    expect(page.showing(other).current?.videoId == "x", "a song that has left the queue")
}
