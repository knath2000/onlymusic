// Mac checks of the Swift files without UIKit or WebKit, run by scripts/test-scripts.sh.
// With `--live <videoId>` it sends the real stream request instead (never part of the test run).
import Foundation

func expect(_ condition: Bool, _ label: String) {
    guard condition else {
        print("swift-checks: FAILED \(label)")
        exit(1)
    }
}

let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--live" {
    print(await StreamProbe.run(videoId: arguments[2]).summary)
    exit(0)
}

func parse(_ json: String, http: Int = 200) -> (StreamProbe.App, URL?) {
    StreamProbe.parse(Data(json.utf8), http: http)
}

let secret = "https://manifest.googlevideo.com/secret"
let (good, url) = parse(#"{"playabilityStatus":{"status":"OK"},"adPlacements":[],"streamingData":{"hlsManifestUrl":"\#(secret)"}}"#)
expect(good.outcome == .ok && good.hls && !good.ads && url != nil, "stream offered")
expect(!good.summary.contains("secret"), "no address in the summary")
expect(!good.isUsable, "not usable before the playlist was fetched")

expect(parse(#"{"playabilityStatus":{"status":"OK"},"adSlots":[{}]}"#).0.ads, "ads seen")
let (none, noURL) = parse(#"{"playabilityStatus":{"status":"OK"},"streamingData":{}}"#)
expect(none.outcome == .ok && !none.hls && noURL == nil && !none.isUsable, "answer without a stream")

let bot = parse(#"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you’re not a bot"}}"#).0
expect(bot.outcome == .bot, "bot check")
expect(parse(#"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm your age"}}"#).0.outcome == .other, "age check is not a bot check")
expect(parse("", http: 403).0.outcome == .http403, "403")
expect(parse("", http: 429).0.outcome == .http429, "429")
expect(parse("<html>", http: 200).0.outcome == .other, "unreadable answer")

let separate = StreamProbe.playlist("""
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",NAME="Default",URI="\(secret)"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",URI="\(secret)"
#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="avc1.4D401F,mp4a.40.2",RESOLUTION=640x360,AUDIO="234"
\(secret)
""")
expect(separate == .init(audioTracks: 1, variants: 1, codecs: ["avc1", "mp4a"]), "separate audio track")
let audioOnly = StreamProbe.playlist("#EXTM3U\r\n#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS=\"mp4a.40.2\"\r\n\(secret)")
expect(audioOnly == .init(audioTracks: 1, variants: 1, codecs: ["mp4a"]), "audio-only variant")
let base = URL(string: "https://example.com/a/master.m3u8")!
let choice = """
#EXT-X-MEDIA:URI="low.m3u8",TYPE=AUDIO,GROUP-ID="233",DEFAULT=YES
#EXT-X-MEDIA:URI="dub.m3u8",TYPE=AUDIO,GROUP-ID="234",DEFAULT=NO
#EXT-X-MEDIA:URI="good.m3u8",TYPE=AUDIO,GROUP-ID="234",DEFAULT=YES
#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="avc1.4D400C,mp4a.40.5",AUDIO="233"
#EXT-X-STREAM-INF:BANDWIDTH=2,CODECS="avc1.4D400C,mp4a.40.2",AUDIO="234"
"""
expect(StreamProbe.audioURL(in: choice, base: base)?.absoluteString == "https://example.com/a/good.m3u8", "better audio, default language, relative address")
expect(StreamProbe.audioURL(in: "#EXT-X-STREAM-INF:CODECS=\"avc1.1,mp4a.40.2\"\nvideo.m3u8", base: base) == nil, "no separate audio")

func accepts(_ action: String, _ source: NativeButton.Source, after: Double, interrupted: Bool = false) -> Bool {
    NativeButton.accepts(action, from: source, sinceTakeover: after, interrupted: interrupted)
}
expect(!accepts("pause", .page, after: 0.3), "a command as native starts is not a press")
expect(!accepts("play", .page, after: 0.3), "nor is play")
expect(!accepts("pause", .page, after: 60, interrupted: true), "nor during a call")
expect(accepts("pause", .page, after: 5), "a later one is a press")
expect(accepts("nexttrack", .page, after: 0.3), "next is always a press")
expect(accepts("pause", .app, after: 0.1, interrupted: true), "the app's own buttons always work")
expect(accepts("play", .tap, after: 0), "so does the page's play button")

expect(StreamProbe.playlist("not a playlist").isEmpty, "empty playlist")

expect(StreamProbe.family("192.168.1.2") == "v4", "v4")
expect(StreamProbe.family("fe80::1%en0") == "v6", "v6")
expect(StreamProbe.family("::ffff:192.168.1.2") == "v4", "v4 written as v6")
expect(StreamProbe.family(nil) == "unknown", "no address")

checkPageCalls()
checkNavigation()
checkTrackGuard()

print("swift-checks: all checks passed")
