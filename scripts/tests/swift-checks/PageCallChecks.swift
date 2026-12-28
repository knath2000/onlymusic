import Foundation
import JavaScriptCore

/// Runs the generated scripts in a real JavaScript engine.
func checkPageCalls() {
    let context = JSContext()!
    context.evaluateScript("""
    var window = this, got = [];
    window.__onlymusicBg = {
      remoteSeek: function (t) { got = [t]; return true; },
      isPlaying: function () { throw new Error('broken'); },
      hasTrack: function () {}
    };
    window.__onlymusic = {
      restore: function () { got = Array.prototype.slice.call(arguments); return true; },
      updateNative: function () { got = Array.prototype.slice.call(arguments); return true; },
      resumeFromNative: function () { got = Array.prototype.slice.call(arguments); return true; }
    };
    """)
    func run(_ call: PageCall) -> JSValue { context.evaluateScript(call.source) }
    func arguments() -> [Any] { context.objectForKeyedSubscript("got").toArray() }

    expect(run(.remoteSeek(12.5)).toBool() && arguments()[0] as? Double == 12.5, "a number arrives")
    _ = run(.remoteSeek(-3))
    expect(arguments()[0] as? Double == 0, "never before the start")
    _ = run(.remoteSeek(.nan))
    expect(arguments()[0] as? Double != -1, "not a number still runs")
    expect(context.exception == nil, "no syntax error")

    let nasty = "a'b\"c\\d\n</script>\u{2028}');alert(1)//"
    expect(run(.restore(videoId: nasty, time: 3, playing: false)).toBool(), "called")
    expect(arguments()[0] as? String == nasty, "text arrives unchanged")
    expect(arguments()[2] as? Bool == false, "a flag arrives")
    _ = run(.resumeFromNative(videoId: "x", time: nil, playing: true))
    expect(arguments()[1] is NSNull, "no time")
    _ = run(.updateNative(playing: true, time: 7.5))
    expect(arguments()[0] as? Bool == true && arguments()[1] as? Double == 7.5, "native's state arrives")

    expect(run(.isPlaying).isNull, "a function that throws")
    expect(run(.hasTrack).isNull, "a function that answers nothing")
    expect(run(.shouldBePlaying).isNull, "a missing function")
    context.evaluateScript("delete window.__onlymusic")
    expect(run(.next).isNull, "a missing script")

    context.evaluateScript("""
    ['move', 'runMenu', 'selectChip', 'cycleRepeat'].forEach(function (name) {
      window.__onlymusicPlayer = window.__onlymusicPlayer || {};
      window.__onlymusicPlayer[name] = function () { got = [name].concat(Array.prototype.slice.call(arguments)); return true; };
    });
    """)
    func player(_ call: PageCall) -> String {
        _ = run(call)
        return context.evaluateScript("JSON.stringify(got)").toString()
    }
    expect(player(.moveSong(key: "q0:a'b\"c", to: 2)) == #"["move","q0:a'b\"c",2]"#, "a song's key and place")
    expect(player(.runMenu(key: "q0:a", item: "1:MIX")) == #"["runMenu","q0:a","1:MIX"]"#, "a menu row")
    expect(player(.selectChip(3)) == #"["selectChip",3]"#, "a whole number")
    expect(player(.cycleRepeat) == #"["cycleRepeat"]"#, "no arguments")
}
