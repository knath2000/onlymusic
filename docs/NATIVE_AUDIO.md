# Native AVPlayer / gapless playback

Status: **N1 (one track, on request) works on the iPhone in build 5 (§5.2); several N1 checks are still open.** The web player is still the default. v0.1 ships web playback (YouTube Music's own
player in `WKWebView`) with the background and lock-screen engine forked from Onlyu. This document
is the plan for adding a native `AVPlayer`/`AVQueuePlayer` owner so tracks can be gapless (and
optionally crossfaded) without giving up the web fallback.

The guiding rule: **the web player stays the default engine.** Native playback is an opt-in owner
that must fall back to the web player at the current position on any error (no direct stream,
ads in the response, signature failure, AVFoundation failure, 10 s without progress).

## 1. What “native AVPlayer / gapless” means here

| Capability | Web playback (v0.1) | Native owner |
| --- | --- | --- |
| Streaming, SABR, PoToken, signatures | YTM web player | `MusicStreamResolver` + optional signature solver |
| Background play / lock screen | `background.js` + `BackgroundPlaybackKeeper` + `WebFallbackRemoteControl` (works now) | native player owns the non-mixable playback session + `MPRemoteCommandCenter` |
| Gapless between queue tracks | YTM web player's own queue (usually short gap, not true gapless) | `AVQueuePlayer` with the next item preloaded |
| Crossfade | no | two players with volume ramp (Stage B.2) |
| Audio quality | whatever YTM web negotiates (AAC on WebKit) | guest ≈128 kbps AAC; signed-in Premium ≈256 kbps AAC (needs solver) |
| CarPlay / Siri / richer Now Playing | limited (web session + our remote proxy) | natural fit |
| UI, queue, search, library, lyrics | YTM web app | YTM web app (unchanged) |

Two staged implementations share one native core:

- **Stage A — handoff.** The web player remains the owner while in the foreground; native keeps a
  muted `AVPlayer`/`AVQueuePlayer` in sync with the current track and hands audio to it when the
  app leaves the foreground (lock screen, app switch), then hands back on return. This is what
  Onlyu’s `NativeAudioHandoff.swift` + `native-audio.js` did for video, adapted for music and
  extended so the handoff is only accepted when the next track is already queued (otherwise a
  locked music session would stop at track end).
- **Stage B — native-primary.** Native owns playback from the first track; the web UI only issues
  transport/queue intents and shows state. This is where real gapless and crossfade live, and it is
  the design Kaset (macOS, WebKit + AVFoundation) uses.

Recommended path: build the shared `NativePlaybackCoordinator` + resolver + queue player first,
validate a Stage A handoff on device (lock screen survives auto-advance), then flip the default to
Stage B once the queue mirror and history reporting are solid. Keep a diagnostics switch
(`ONLYMUSIC_NATIVE_AUDIO=0|1|handoff`) throughout.

## 2. What is known about YouTube Music streams (2026-12)

From the research in [RESEARCH.md](RESEARCH.md) and Kaset’s ADR-0058:

- The mobile web app uses the **`WEB_REMIX`** InnerTube client (client id 67): `/youtubei/v1/player`
  for playback and `/youtubei/v1/next` for queue/radio continuations. The adblock layer already
  covers these endpoints.
- Music player responses expose **audio-only AAC** formats:
  - guest (anonymous visitor id): itag **140**, ≈128 kbps AAC, as one fragmented MP4 **file** and as
    **HLS segments**;
  - signed-in Premium: itag **141**, ≈256 kbps AAC, offered only to the signed-in Music player
    request. The URL is protected by a ciphered `signature` and an `n` parameter transformed by the
    player script; Kaset solves both with the yt-dlp/ejs solver (~2 s once per player version, then
    milliseconds per track).
- AVFoundation mishandles the plain AAC **file** (reports twice the real length and does not end
  the item when audio ends; some visitor ids get the file refused past ~1 MiB). Kaset therefore
  plays **HLS playlists built from byte ranges** of the file’s segment index, or the HLS manifest
  when present. Treat this as a required part of the resolver, not an optimisation.
- Free (non-Premium) accounts can receive **ads** in an on-demand player response. Kaset stops
  requesting Premium streams once a response shows ads. For Onlymusic the rule is simpler: if the
  response that produced the candidate contained ad fields (before our pruning) or the player is in
  an ad state, do **not** hand the URL to native; stay on the web path (the web player has its
  response pruned by `adblock.js`).
- The web player itself already solves signatures, PoToken and SABR. The cheapest candidate source
  for Stage A is therefore the page: `ytmusic-player.playerApi.getPlayerResponse()` while the
  current track plays, or the `/youtubei/v1/player` response observed by a hook. If the response
  has only `serverAbrStreamingUrl` / no direct audio URLs, Stage A simply has no candidate and the
  web fallback stays in control (this is the same no-go condition Onlyu hit for video, but music
  has direct AAC formats more often, especially for free accounts).
- For Stage B the resolver must make its own request. It can reuse the page’s `fetch` (same-origin,
  cookies, and already adblock-hooked) through `music.js`, or send the request from Swift with the
  web view’s cookies + visitor data. Start with the page-side request; move to Swift only if play
  reporting needs it.
- **Play history / recommendations.** Native playback is not visible to YTM unless it is reported
  the way the web player reports it. Kaset reports played seconds on the response’s schedule (and
  once more when the track is left). Without this, Recently played and recommendations will not
  learn from native listening. Stage B acceptance includes history updating.

### 2.1 What Onlyu found on the same iPhone (2026-12-25)

Onlyu now plays videos natively, and its results change the stream order above:

- Its page offered no usable stream: audio formats had no direct links (SABR-only), and the one page
  checked for HLS had none. Not yet known for YouTube Music.
- One cookie-free request as the `IOS_PRODUCER` client returned an HLS manifest that AVPlayer plays.
- That request sometimes meets the bot check. It did over IPv6 on home Wi-Fi and cellular; the same
  video played over IPv4 through a VPN. Whether IPv6 itself is the cause is not proven.
- Rules carried over: no login cookies on such requests, no workaround for a bot check, no retries,
  and never log a stream address.

## 3. Components

```
Onlymusic/Playback/
  NativePlaybackCoordinator.swift   owns the mode (web / handoff / native), the current owner,
                                    the queue mirror, and all owner transitions
  MusicStreamResolver.swift         asks for / parses a track's player response; selects AAC audio;
                                    builds a playable HLS URL (byte-range playlist when needed)
  SignatureSolver.swift             (Premium 256 kbps only, later) yt-dlp/ejs solver in JSCore
  NativeQueuePlayer.swift           AVQueuePlayer, current + preloaded next, end/advance, seeks,
                                    clock sync, crossfade pairing (Stage B.2)
  NativeRemoteControl.swift         exclusive audio session, MPRemoteCommandCenter targets,
                                    MPNowPlayingInfoCenter metadata/artwork/progress
Onlymusic/Scripts/
  native-audio.js                   page-side candidate extraction + yield/resume shim, or folded
                                    into music.js if it stays small
```

### 3.1 `NativePlaybackCoordinator`

- State: `mode` (web, handoff, native, fallback), `owner` (`.web` or `.native`), `ownershipToken`
  for stale async work, mirrored queue (`[videoId]`, current index), current track metadata.
- Receives from `music.js` (or its extension): `trackChanged`, `queueChanged`, `audioCandidate`
  (Stage A), `webClock` samples, `adsDetected`.
- Decides when native may own audio:
  - handoff: web is playing, a candidate exists, and a next-track candidate is ready (or the queue
    end is known);
  - native: user enabled native mode and resolver succeeded for current + next.
- Implements `willResignActive()`, `didEnterBackground()`, `didBecomeActive()`,
  `resumeAfterInterruption()` so `BackgroundPlaybackKeeper` can delegate instead of always using
  the web-fallback remote controller.
- Owns fallback: on any failure call `fallbackToWeb(at: clock)` which tells `music.js` to seek the
  web player to the current native clock, restore its mute state and resume, then returns the
  shared non-mixable playback session (no category switch) and reinstalls `WebFallbackRemoteControl` as needed.

### 3.2 `MusicStreamResolver`

- Input: `videoId`, optional `itag` preference (140/141), audio track selection (original audio;
  dubs preference), cookies/visitor data.
- Request: `POST /youtubei/v1/player?prettyPrint=false` with a `WEB_REMIX` context (`clientName:
  WEB_REMIX`, `clientVersion`, `hl/gl`, `visitorData`) and `playbackContext.contentPlaybackContext`
  (`html5Preference`, signature timestamp where required). In Stage A, prefer the response already
  captured by the page.
- Output: `{ url, isHLS, itag, bitrate, mime, duration, expiresAt, adFree }` or a typed failure
  (`noDirectAudio`, `ads`, `loginRequired`, `signatureFailed`, `expired`).
- URL selection order: HLS manifest → byte-range HLS from the file’s segment index → fail (never
  hand AVFoundation the bare fragmented MP4 file).
- Cache per `videoId` until `expiresAt` minus a margin; invalidate on 403.
- Signature handling: Stage A relies on the page’s already-resolved response; Stage B guest 128
  kbps should not need the solver; Stage B Premium adds `SignatureSolver` (yt-dlp/ejs in isolated
  `JSContext`s, no bridge) behind a setting, with guest fallback when it fails.

### 3.3 `NativeQueuePlayer`

- `AVQueuePlayer` with at most two items (current + next). `replaceCurrentItem`/`insertItem` on
  advance; KVO on `currentItem`, `status`, `timeControlStatus`, `rate`.
- End of current item is detected via `AVPlayerItemDidPlayToEndTime` on the current item and
  confirmed against the coordinator’s expected next `videoId` (queue edits can race).
- Preloads the next track while the current plays. If resolution for the next track is not ready
  before the current ends, the player pauses at the boundary until it resolves (or falls back to
  web at that position) — never auto-plays an unexpected track.
- Clock model: native clock is authoritative while native owns audio; web clock is authoritative
  while web owns audio. Samples use the `<video>`/playerApi time, not the player-bar DOM.
- Crossfade (Stage B.2): two `AVPlayer`s and a linear/smoothstep volume ramp over a bounded overlap
  (default 5 s, max half of either track); any seek, queue edit or fallback cancels the overlap.
- Failure policy: item failed / stalled for 10 s while playing → `fallbackToWeb(at:)`.

### 3.4 `NativeRemoteControl`

- Relies on the app-wide non-mixable playback session and installs `MPRemoteCommandCenter` handlers (play/pause/toggle/seek/
  next/previous/changeRate if needed) while native owns audio; publishes Now Playing with title,
  artist, album/artwork, duration, elapsed, rate. Re-asserts session/targets on a 500 ms tick
  against WebKit resetting the shared session.
- Delegates next/previous to the coordinator’s queue handling; seek maps to the queue player.
- Exactly one owner: when native is active, `WebFallbackRemoteControl` declines `install()` and
  commands (it already has the single-owner structure to extend with an `ownsPlayback` check).

## 4. Integration contract with the v0.1 shell

1. `BackgroundPlaybackKeeper` gets an optional `nativeCoordinator` and forwards lifecycle events
   to it before its web-fallback logic. On `didBecomeActive` it asks the coordinator to hand back
   and only installs/uninstalls `WebFallbackRemoteControl` when the web path is the owner.
2. `PlaybackAudioSession` has one stable non-mixable playback category configured at launch and
   shared with WebKit; there is no mixable/exclusive mode switch. The native owner calls
   `activate()` only when it must (re)activate the session (e.g. after a media-services reset or
   interruption) and never changes category or deactivates while audio is still playing. On
   foreground return the keeper calls `deactivateIfIdle()` only when playback is actually idle.
3. `music.js` gains (or `native-audio.js` adds): `yieldToNative(clockMs)` (mutes + pauses the web
   video and reports the exact clock), `resumeFromNative(clockMs, playing)` (seeks + restores mute
   and play state), `audioCandidate` extraction, and a `window.__onlymusicHandoff` shim
   (`active()`, `isPlaying()`, `onLeaveForeground`) that `background.js` already honours.
4. `WebFallbackRemoteControl` and `NativeRemoteControl` never both handle a remote command.
5. Diagnostics gets a `Playback owner: web|handoff|native|fallback` row plus resolver/queue-player
   log lines; `BridgeMessage` gets `nativeAudio` / `queue` message types.
6. `ScriptLoader.modules` registers any new JS module at document start, top frame only.

## 5. Milestones and acceptance criteria

| Step | Deliverable | Acceptance on device (free account, iPhone 14 Pro / iOS 27.4) |
| --- | --- | --- |
| N0 (built, build 2; first phone result in, more in §5.2) | Stream test in the diagnostics sheet, no playback | §5.1 |
| N1 (built, build 5; works on the iPhone, some checks open, §5.2) | `NativeQueuePlayer` + `NativeRemoteControl`, manual “Play current track natively” diagnostics action | Track plays through AVPlayer; clock matches web; lock-screen controls/artwork work; kill/fail falls back to web at the same time. |
| N2 | Stage A handoff with next-track preloading | Play a queue of 5 tracks; lock screen; let **two tracks auto-advance** under lock with no audible gap longer than ~0.5 s and no silence; unlock resumes web at the matching time. Locked session with no next-track candidate stays on web. |
| N3 | Stage B native-primary with YTM UI transport + queue mirror | Tapping play/pause/next/previous/seek in the web UI drives native; queue changes, repeat/shuffle, radio continuation; 10-minute run with no desync; fallback on a track with no direct stream. |
| N4 | History reporting + quality | Recently played shows native-played tracks; Premium account receives 256 kbps where the solver succeeds, otherwise guest 128 kbps; no ads are heard on a free account. |
| N5 (optional) | Crossfade + CarPlay/Siri | Crossfade at 0/5/12 s settings with seek/queue edits cancelling cleanly; CarPlay Now Playing/next/prev. |

### 5.1 N0: stream test

"Test current track" in the diagnostics sheet checks two sources for the loaded track:

- **page** — `music.js` `streamProbe()`: what the page's own response offers (no request);
- **app** — `Playback/MusicStreamResolver.swift`: one cookie-free `IOS_PRODUCER` request, plus one fetch of
  the playlist it names. It identifies itself as another YouTube app, as Onlyu's does.

A Mac run on 2026-12-26 returned a playlist with separate audio tracks for one public track. Onlyu
showed that a Mac result doesn't predict the phone's, so only the phone checks (TESTING §5.1) count.

| Phone result | Next step |
| --- | --- |
| Page offers HLS or direct audio without ads | Plan N1 on the page's stream |
| Only the app request works, on every track | Plan N1 on that, with the web player as fallback |
| Some bot checks | Decide: native first with web fallback, as in Onlyu, or stop |
| Neither works for music tracks | Stop native work and keep the web player |

A working stream doesn't prove gapless playback; N1 and N2 test that.

First iPhone result (2026-12-26, home Wi-Fi, IPv6, VPN off, one audio-only song): the page offered
only ciphered SABR audio, with ads, so the page route is out for that track. The app request
returned a stream without ads or a bot check. One track says little about reliability.

### 5.2 N1: one track, on request

`Playback/NativePlayback.swift`, started by "Play this track natively" in the diagnostics sheet.

- One stream request per tap, no retries. The audio-only HLS playlist is played (AAC-LC, about
  128 kbps), so no video is downloaded. Without a separate audio playlist native doesn't start.
- The web player keeps playing until the stream is ready, then yields. It takes over again at
  native's position on failure and on "Return to web player"; at the end of the track and on
  next/previous it changes track itself. Picking another track or position in the page also ends
  native. Since build 7 the page's player bar shows native's state and controls it, including seeking
  (USERSCRIPTS §3.5).
- Taking the sound from the page can send it a play/pause command nobody pressed (seen on the
  iPhone within a second of each start, not in the simulator). `PlayIntent` ignores those: through
  the page, in the first 2 s and during interruptions. The log shows each command and its use.
- WebKit taking the sound back interrupts the app's own session and never ends it.
  `BackgroundPlaybackKeeper` ignores an interruption within 2 s of native's release, and leaves
  interruptions to `NativePlayback` while native owns the sound.
- WebKit is a second Now Playing client (`com.apple.WebKit.GPU`) and keeps the lock screen for a
  few seconds after its page pauses. Buttons pressed then reach the page, which passes them to
  native (USERSCRIPTS §3.5). Until iOS drops WebKit's entry (about 6 s after locking in the
  simulator) the lock screen can show the page's old position and no artwork.
- `ONLYMUSIC_NATIVE_FAIL=start|play` (Debug) forces a failure before starting or 8 s in.
  `ONLYMUSIC_EASY_DIAGNOSTICS=1` (Debug) opens the sheet with a two-finger tap, for the simulator.

iPhone, build 4 (2026-12-26): the stray command is confirmed. iOS sent the page `pause` within a
second of native starting; it was ignored and native kept playing.

The same run showed that pressing the page's play button paused native, but the page didn't stay
paused: WebKit ignored the pause (`paused=false` right after it) and the web player ran on from
6.35 s to 21.35 s while native still counted as the owner. Build 5 repeats the pause every 100 ms
until the page has stayed paused for 0.5 s. If it won't pause within 2 s, the page gets the sound
back, so it never runs on under native. An interruption the page causes no longer changes what the
user asked for, and native resumes after one only if the user wanted it playing. The simulator
doesn't ignore pauses by itself; a test copy that ignored them for 0.8 s showed the same log line
and recovered on each of three presses. On the iPhone the user
reported that build 5 works (2026-12-26); no log was captured, so how often the pause had to be
repeated there is unknown.

Simulator (iOS 27.3, signed out, 2026-12-26): start, return, lock, pause/play/seek from the lock
screen, track end while locked, page play and both forced failures passed. The simulator doesn't
draw the lock-screen play buttons (same with the previous commit), but they work.

Build 6 restructured this code with no intended change in behaviour. In the simulator YouTube refused
the stream (`result=bot`), and the web player kept playing as intended. The player was therefore
tested with a local test tone in place of the stream: start, page button, lock, pause/play/seek/next
on the lock screen, track end while locked and both forced failures passed. On the iPhone the user
reported that a real track plays natively on build 6 (2026-12-26); no log was captured. Cellular and
N1.4–N1.6 in TESTING.md are still open.

Build 7 (2026-12-27): on build 6 the user reported that after starting native mid-song the media
controls showed a play button and a progress bar that didn't move. The page's bar was drawn from the
paused page, and dragging it moved only that page. The bar is now connected to native, and the page is
muted meanwhile so that WebKit gives up its lock-screen entry. Muting could make WebKit change the
app's audio category, so native checks it every second and logs `audio session restored`.
In the simulator the lock screen went to native 1.1 s after the start, against 15 s without muting, and
the audio category never changed. Not yet tested on the iPhone (TESTING §5.2, N1.7–N1.10).

Not covered: gapless, preloading, history and Premium quality. The audio segments carry no visible
trimming information, so N2 must measure whether gaps are inaudible.

### 5.3 Native player for every song

Built in build 12: `NativePlayback` plays the queue, `NativeQueue` decides what is next, `NativeAutoStart`
decides when to start. Player: Native / Web in the diagnostics sheet is the only setting.

| Situation | What happens |
| --- | --- |
| A song is picked in the page | The web player starts it. Native takes over after 1 s of steady playback, app open, no ad |
| A song ends; next; previous; a pick in the native queue | Native plays it. The page stays paused on the song it handed over |
| The last known song, with autoplay on | The web player plays it, so that the page adds more songs. Native takes over again if the app is open |
| Native can't get or play a song | The web player plays it from the same position. Native tries again with the next song |
| 3 refusals in a row | Web only for 15 minutes |
| That web song isn't heard within 8 s, app away | Native goes on with the song after it, 3 times at most |
| iOS ends the page while the app is away | Native plays on; the page is loaded again on return, with the queue YouTube then gives |

**The page is left alone.** Moving its place (`SET_INDEX`) makes it load and play, and on the iPhone that
interrupted native at 3 of 3 song changes (build 9). With the page left alone: 4 of 4 fine on the iPhone with
the app open (build 9012, a throwaway copy), and in the simulator open and locked. Like, lyrics and comments
for native's song come from one `next` request (USERSCRIPTS §5.3).

**The next stream** is asked for once, 10 s into a song, and waits in the `AVQueuePlayer`.

**Shuffle** makes YouTube Music start another song, also with the web player. It starts in the web player and
native takes over.

**Known cost:** the page only plays the songs the web player starts, so most songs heard natively probably
don't reach Recently played or the recommendations. Accepted for now.

**Open:** song changes while locked, the web player taking over another song, and the gap between songs, all on
the iPhone (TESTING §5.3).

## 6. Risks and non-goals

- **Signature / PoToken / SABR drift**: YouTube changes player scripts and stream availability;
  Stage A inherits the page’s solved response to dodge most of this, Stage B must keep a guest
  fallback and web fallback.
- **Ads on native streams**: only ad-free responses are eligible; SSAI cannot be pruned, so those
  tracks stay on web.
- **Play history/recommendations** can silently degrade if reporting is skipped; N4 gates Stage B
  becoming default.
- **AVFoundation file quirks** (doubled duration, no end event) make the byte-range HLS step
  mandatory.
- **Free account only** is the v1 target: 128 kbps AAC via guest/no-ad response. Premium bitrate
  and solver are explicitly later.
- **Non-goals for Phase 5**: offline downloads, rewriting browse/search/lyrics natively, replacing
  YTM authentication, video playback outside the web view.
