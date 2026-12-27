import Foundation

/// Cases seen on the iPhone or in the simulator (docs/NATIVE_AUDIO.md §5.2). Native takes the
/// sound at second 0.
func checkPlayIntent() {
    func at(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
    func started() -> PlayIntent { PlayIntent(tookSoundAt: at(0)) }

    // Stray commands.
    var intent = started()
    expect(intent.press(.pause, from: .page, isPlaying: true, at: at(0.3)) == .ignored, "a command as native starts is not a press")
    expect(intent.press(.play, from: .page, isPlaying: true, at: at(0.4)) == .ignored, "nor is play")
    expect(intent.wantsPlaying, "and changes nothing")
    expect(intent.press(.next, from: .page, isPlaying: true, at: at(0.5)) == .next, "next is always a press")
    intent = started()
    expect(intent.press(.pause, from: .app, isPlaying: true, at: at(0.1)) == .pause, "the app's own buttons always work")
    expect(!intent.wantsPlaying, "a pause is remembered")

    // Buttons that reach the page say play or pause by what the page believes.
    intent = started()
    expect(intent.press(.play, from: .page, isPlaying: true, at: at(5)) == .pause, "a press while playing pauses")
    expect(intent.press(.play, from: .page, isPlaying: false, at: at(7)) == .play, "and the next one plays")
    expect(intent.press(.toggle, from: .app, isPlaying: true, at: at(9)) == .pause, "toggle follows the player")
    expect(intent.press(.toggle, from: .app, isPlaying: false, at: at(10)) == .play, "both ways")
    expect(intent.press(.seek, from: .page, isPlaying: true, at: at(12)) == .seek, "seek")

    // The page's player bar shows native's state, so it means what it says, at any time.
    intent = started()
    expect(intent.press(.pause, from: .bar, isPlaying: true, at: at(0.3)) == .pause, "the bar's pause counts as native starts")
    expect(intent.press(.pause, from: .bar, isPlaying: false, at: at(1)) == .pause, "pause never plays")
    expect(intent.press(.play, from: .bar, isPlaying: false, at: at(5)) == .play, "play")
    expect(intent.press(.play, from: .bar, isPlaying: true, at: at(6)) == .play, "play never pauses")
    expect(intent.press(.seek, from: .bar, isPlaying: false, at: at(7)) == .seek && intent.wantsPlaying, "seek changes nothing else")
    _ = intent.interruptionBegan(at: at(60))
    expect(intent.press(.play, from: .bar, isPlaying: false, at: at(61)) == .play, "and works during a call")

    // One press can arrive both ways.
    intent = started()
    expect(intent.press(.pause, from: .app, isPlaying: true, at: at(5)) == .pause, "through the app")
    expect(intent.press(.pause, from: .page, isPlaying: false, at: at(5.2)) == .repeated, "and again through the page")
    expect(!intent.wantsPlaying, "counts once")
    expect(intent.press(.play, from: .app, isPlaying: false, at: at(5.3)) == .play, "the same way twice is two presses")

    // A call.
    intent = started()
    expect(intent.interruptionBegan(at: at(60)) == .paused(wasWanted: true), "a call")
    expect(intent.press(.pause, from: .page, isPlaying: false, at: at(61)) == .ignored, "not a press during a call")
    expect(intent.interruptionEnded(shouldResume: true, isPlaying: false), "resumes after it")
    expect(intent.wantsPlaying, "and is wanted again")

    intent = started()
    _ = intent.interruptionBegan(at: at(60))
    expect(!intent.interruptionEnded(shouldResume: false, isPlaying: false), "not if iOS says no")
    expect(!intent.wantsPlaying, "then it stays paused")

    intent = started()
    _ = intent.press(.pause, from: .app, isPlaying: true, at: at(50))
    expect(intent.interruptionBegan(at: at(60)) == .paused(wasWanted: false), "a call while paused")
    expect(!intent.interruptionEnded(shouldResume: true, isPlaying: false), "stays paused after it")

    intent = started()
    _ = intent.interruptionBegan(at: at(60))
    expect(intent.press(.pause, from: .app, isPlaying: false, at: at(61)) == .pause, "paused during the call")
    expect(!intent.interruptionEnded(shouldResume: true, isPlaying: false), "that pause holds")

    intent = started()
    _ = intent.interruptionBegan(at: at(60))
    intent.outputLost()
    expect(!intent.interruptionEnded(shouldResume: true, isPlaying: false), "headphones removed during the call")

    // The page held or touched the sound a moment ago.
    intent = started()
    expect(intent.interruptionBegan(at: at(1)) == .causedByPage(playAgain: true), "the page interrupts as native starts")
    expect(intent.wantsPlaying, "still wanted")
    expect(!intent.interruptionEnded(shouldResume: false, isPlaying: true), "already playing again")
    expect(intent.interruptionEnded(shouldResume: false, isPlaying: false), "or tries once more")
    _ = intent.press(.pause, from: .app, isPlaying: true, at: at(1.2))
    expect(intent.interruptionBegan(at: at(1.5)) == .causedByPage(playAgain: false), "a user's pause holds")

    // The page's play button.
    intent = started()
    expect(intent.pressInPage(isPlaying: true, at: at(20)) == .pause, "pauses native")
    expect(intent.pressInPage(isPlaying: false, at: at(25)) == .play, "and resumes it")
    expect(intent.interruptionBegan(at: at(25.5)) == .causedByPage(playAgain: true), "its interruption is the page's")
    expect(intent.press(.pause, from: .page, isPlaying: true, at: at(26)) == .ignored, "so is its command")

    intent = started()
    _ = intent.interruptionBegan(at: at(20))
    expect(intent.pressInPage(isPlaying: false, at: at(20.5)) == .pause, "the interruption was reported before the press")
    expect(!intent.isInterrupted, "and wasn't a call")
    intent = started()
    _ = intent.interruptionBegan(at: at(20))
    expect(intent.pressInPage(isPlaying: false, at: at(30)) == .play, "a press later in a call plays")
}
