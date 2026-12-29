import Foundation

func checkNativeAutoStart() {
    func at(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
    func web(_ id: String = "a", _ elapsed: Double = 5, playing: Bool = true, buffering: Bool = false, ad: Bool = false) -> WebNowPlaying {
        WebNowPlaying(videoId: id, title: "", artist: "", artwork: "", duration: 100, elapsed: elapsed, rate: 1, playing: playing,
                      buffering: buffering, ended: false, endOfQueue: false, intent: true, ad: ad)
    }
    /// Plays for 3 s; true if native would have started.
    func starts(_ auto: inout NativeAutoStart, _ id: String = "a", from second: Double = 0, open: Bool = true,
                buffering: Bool = false, playing: Bool = true, ad: Bool = false) -> Bool {
        (0...3).map { auto.shouldStart(web(id, 5 + Double($0), playing: playing, buffering: buffering, ad: ad),
                                       appIsOpen: open, at: at(second + Double($0))) }.contains(true)
    }

    var auto = NativeAutoStart(isChosen: true)
    expect(!auto.shouldStart(web(), appIsOpen: true, at: at(0)), "not at once")
    expect(!auto.shouldStart(web("a", 5.5), appIsOpen: true, at: at(0.5)), "not before a second")
    expect(auto.shouldStart(web("a", 6), appIsOpen: true, at: at(1)), "after a second of playing")
    expect(!auto.shouldStart(web("b", 1), appIsOpen: true, at: at(2)), "another song starts over")

    for (name, blocked) in [("app away", { (a: inout NativeAutoStart) in starts(&a, open: false) }),
                            ("paused", { starts(&$0, playing: false) }), ("buffering", { starts(&$0, buffering: true) }),
                            ("an ad", { starts(&$0, ad: true) })] {
        var fresh = NativeAutoStart(isChosen: true)
        expect(!blocked(&fresh), "not with: \(name)")
    }
    var web1 = NativeAutoStart(isChosen: false)
    expect(!starts(&web1), "not when Web is chosen")
    web1.choose(true)
    expect(starts(&web1), "until Native is")
    var stuck = NativeAutoStart(isChosen: true)
    expect(!(0...3).map { stuck.shouldStart(web("a", 5), appIsOpen: true, at: at(Double($0))) }.contains(true), "not while the position stands still")

    // A song that failed is left to the web player, once.
    var failing = NativeAutoStart(isChosen: true)
    failing.failed("a")
    expect(!starts(&failing), "not the same song again")
    expect(starts(&failing, "b", from: 10), "but the next one")
    expect(starts(&failing, "a", from: 20), "and that one another time")

    // Refusals
    var refused = NativeAutoStart(isChosen: true)
    for (second, id) in [(0.0, "a"), (10, "b")] { refused.refused(id, at: at(second)) }
    expect(refused.pausedUntil == nil && starts(&refused, "c", from: 11), "two refusals")
    refused.refused("c", at: at(20))
    expect(refused.pausedUntil == at(920), "the third stops it for 15 minutes")
    expect(!starts(&refused, "d", from: 900 - 10), "not before")
    expect(starts(&refused, "e", from: 921), "then again")
    refused.refused("f", at: at(1000))
    expect(refused.pausedUntil == nil || refused.pausedUntil! < at(1000), "and counts from the start")
    var mixed = NativeAutoStart(isChosen: true)
    for id in ["a", "b"] { mixed.refused(id, at: at(0)) }
    mixed.succeeded()
    mixed.refused("c", at: at(1))
    expect(mixed.pausedUntil == nil, "a song that played starts the count again")
    refused.choose(true)
    expect(refused.pausedUntil == nil, "choosing Native tries at once")
}
