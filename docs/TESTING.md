# Testing

Device: **Kayla’s iPhone** (iPhone 14 Pro, iOS 27.4). Account: **free (ad-supported) Google
account**. Build: `ONLYMUSIC_LAUNCH=0 scripts/run-device.sh` then open Onlymusic from the home
screen (Debug configuration, inspectable from Safari).

Before each device pass:

```bash
scripts/test-scripts.sh    # syntax + 5 harnesses + the Swift checks (swift-checks)
scripts/build.sh           # unsigned compile check
```

Record pass/fail and the diagnostics snapshot (`Copy diagnostics`) for any failure.

---

## Device pass log

### 2026-12-22 — pass 1 (v0.1.0, build 1)

- **Build / signing / install:** `ONLYMUSIC_LAUNCH=0 scripts/run-device.sh` built and signed with
  Apple Development, installed `com.knath88.onlymusic` on Kayla’s iPhone (iPhone 14 Pro, iOS 27.4).
- **Initial use:** app opened from the home screen and used on the device. User feedback:
  “Awesome job seems to work great so far.”
- **Confirmed:**
  - app launches and is usable for YouTube Music playback in the shell (overall flow, per user);
  - lock-screen / background use appeared to work during the pass (per user’s overall feedback).
- **Not yet individually recorded:** each row of §1–§3 below (diagnostics snapshot values, exact
  lock-screen controls tested, locked auto-advance count, free-account ad capture, `ssai` stat).
  Fill these in on the next pass before claiming the rows device-confirmed.
- **Open observation:** when launched from the Mac via `devicectl` during setup, the device showed
  the native YouTube app in the foreground once with a “◀ Onlymusic” back breadcrumb. It did not
  recur in the user’s own opening of the app, so it is recorded as a possible automatic app
  hand-off to watch for. If reproducible, harden `BrowserController`’s navigation/popup policy or
  the page-side `ytmusic` app-handoff script.

### 2026-12-22 — pass 2 (v0.1.0; lock-gap fix, background v0.5.3)

- **Problem:** locking while a song was playing paused audio for ~1 s, then recovered. Diagnostics
  showed mixable→exclusive→mixable→exclusive session flapping in under a second, an
  `audio interruption began` mid-transition, and `audioSession=failed(unknown)` at
  `didEnterBackground` (the silent mixable fallback cleared the error).
- **Change:** one non-mixable playback session configured at launch, no session calls during
  lock/unlock while media plays, no 500 ms re-assert, deactivate only when idle on foreground
  return, and interruption gating in `background.js` v0.5.3. Details: ARCHITECTURE §7,
  RESEARCH §4.
- **Verification:** `scripts/test-scripts.sh` all pass (including new interruption-gating case in
  `background.test.mjs`); `scripts/build.sh` passes; `scripts/run-device.sh` signed, installed and
  launched on Kayla's iPhone (iPhone 14 Pro, iOS 27.4).
- **Device result:** user tested lock-screen playback and confirmed the fix works great — lock
  playback is seamless with no audible pause. Other §2 rows (remote pause/seek/next, auto-advance,
  call interruption, long locked run) remain to be individually recorded in a full pass.

### 2026-12-24 — pass 3 (playback races and reliability; background v0.6.0)

- **Change:** race fixes for pause/lock, lost headphones, calls and app switching; lock-screen
  controls while paused; between-tracks guard; page recovery; offline view; external links.
- **Verification:** `scripts/test-scripts.sh` (5 harnesses) and `scripts/build.sh` pass.
- **Device checks:** user tested on the iPhone and reported that all of them work
  (diagnostics snapshot not captured):

| # | Step | Result |
| --- | --- | --- |
| R1 | Lock while playing: no gap (**check first**) | Pass |
| R2 | Tap pause and lock at once: stays paused. Scroll and lock at once: keeps playing | Pass |
| R3 | Lock, then remove AirPods within 3 s: stays paused, nothing from the speaker | Pass |
| R4 | Call and Siri, both while playing and after pausing mid-call | Pass |
| R5 | Switch to TikTok within 3 s: Onlymusic yields | Pass |
| R6 | Open and close Control Center quickly 10 times: controls still work | Pass |
| R7 | Lock while paused, then press play. Press next once: exactly one track advances | Pass |
| R8 | 30+ minutes locked with 5+ track changes, including weak signal | Pass |
| R9 | Launch in airplane mode, then reconnect: loads by itself | Pass |
| R10 | Delete-playlist dialog on a throwaway playlist: nothing is clicked for you | Pass |

### 2026-12-26 — pass 4 (native stream test and one native track; builds 2–5)

- **Change:** native stream test (N0) and "Play this track natively" (N1), both only from the
  diagnostics sheet; music v0.4.2, adblock v0.5.0. Web playback is still the default.
- **Verification:** `scripts/test-scripts.sh` (6 harnesses) and `scripts/build.sh` pass.
- **Device checks** (home Wi-Fi, IPv6, VPN off): build 3 paused itself, fixed in build 4. On build 4
  the user reported that everything asked for works. The log agrees except for the page button:

| # | Step | Result |
| --- | --- | --- |
| N0 | Stream found, no ads, no bot check | 5 of 5 requests, 2 different audio-only songs |
| N1.1 | Web only: play, lock | Pass (user) |
| N1.2a | Native keeps playing after it starts | Pass; log: `button pause via page … ignored, not a press` |
| N1.2b | The page's button pauses and resumes native | Build 4: native paused, but the web player ran on. Fixed in build 5: pass (user, no log captured; NATIVE_AUDIO §5.2) |
| N1.2c, N1.3 | Return to web and lock; lock-screen controls | Pass (user); not visible in the copied log |
| N1.4–N1.6 | Next/track end, headphones, calls, more songs, cellular, next day | Not reported yet |

### 2026-12-26 — pass 5 (build 6: restructuring, Swift 6)

- **Change:** same behaviour intended, new structure (ARCHITECTURE §10), Swift 6 mode;
  background v0.6.1, music v0.5.0.
- **Verification:** `scripts/test-scripts.sh`, `scripts/build.sh` and a Release build pass.
- **Simulator** (signed out): web playback and lock-screen buttons; native playback with a local test
  tone (NATIVE_AUDIO §5.2); external and other-app links; the offline view. All pass.
- **Device checks:** the user reported that all four pass on the iPhone (no log or diagnostics
  snapshot captured):

| # | Step | Result |
| --- | --- | --- |
| 1 | Web player: play, lock; no gap (R1, 2.1, N1.1) | Pass (user) |
| 2 | Lock-screen buttons work; a track changes while locked | Pass (user) |
| 3 | Headphones out, a phone call, airplane mode on and off | Pass (user) |
| 4 | Native playback of a real track | Pass (user); network not stated |

- **Not reported yet:** Siri, a long locked run, cellular, and the native checks N1.4–N1.6 (next and
  track end, headphones and calls during native playback, more songs, next day).

### 2026-12-27 — pass 6 (build 7: controls during native playback)

- **Change:** the page's player bar shows and controls native; the page is muted meanwhile; music v0.6.0.
- **Verification:** `scripts/test-scripts.sh` and `scripts/build.sh` pass.
- **Simulator** (iOS 27.3, signed out, real streams of audio-only songs), all pass:
  - full and mini player: pause button and moving bar after the start, pause and play, page stays paused;
  - tap and drag on the full player's bar, playing and paused: native follows, no jump back;
  - lock screen: native's title, artwork and position; no `audio session restored`, no interruption;
  - return to web (playing and paused), next in the page, track end, forced failure: page unmuted, and
    at native's position where the track stays the same.
- **Found and fixed here:** the mini player's progress line stayed put (the page has two
  `ytmusic-player-bar`); muting at the hand-over left the lock screen empty (USERSCRIPTS §3.5).
- **Not tested:** Control Center and lock-screen buttons (the simulator doesn't draw them), next and
  track end while locked, headphones, calls. Music videos don't play in this simulator (no decoder).
- **iPhone checks are open:** N1.7–N1.10 in §5.2.

---

### 2026-12-27 — player data (no build number yet)

- Scripts and Swift checks pass; device build compiles.
- **Simulator, signed out, real page:** snapshot, menu, lyrics, comments, pause, play, seek, repeat, shuffle,
  autoplay, chips, picking, reordering and closing the page's player all work.
- **Not tested:** like, dislike, save and library rows while signed in; the iPhone.

---

### 2026-12-27 — player screens over web sound (build 8)

- Scripts and Swift checks pass; device build compiles.
- **Simulator, signed out, real page (iPhone 18 Pro):** a song opened in the page, and a second one while it
  plays; mini bar, and dragging between it and the full player; seek, pause; swiping the cover; menu, Add to
  queue, Go to album; queue: pick, reorder, remove; lyrics, comments; Like asks to sign in.
- **iPhone SE size:** the cover shrinks and everything fits; Next and Shuffle in a playlist.
- **Found and fixed here:** closing the page's player too early cancelled the song; removing an earlier song
  made the player disappear; lyrics and comments could be the last song's just after a change.
- **iPhone 14 Pro, signed in, 2026-12-27:** the user reports all good: locking while playing and the lock-screen
  buttons, Like, Save, the menu, AirPlay, and the drags.
- **Not tested:** VoiceOver; large text. Which signed-in menu rows appear wasn't noted.

---

### 2026-12-28 — page following under native sound (build 9, a throwaway test copy)

Build 9 isn't in the repo. After about 40 s of each song, native kept playing while the muted page went to its
next song and paused it; then native switched. The user reports everything looks good. The log doesn't show
the same for the sound:

| Check | Result |
| --- | --- |
| The page follows (simulator, signed out) | Pass: 4 of 4, 3 of them in the background; no gap |
| The page reaches the next song (iPhone, app open) | Pass: 3 of 3, in 2.4–2.9 s |
| Native's sound carries on meanwhile (iPhone, app open) | **Fail: 3 of 3 interrupted.** iOS reported an interruption lasting about 1.1 s that ended with `resume=0`; native stayed paused and the next song was loaded but not playing. Twice the log then shows Play being pressed |
| The same while locked (iPhone) | Not reached: native was already paused when the app was left. The 7-song run never finished |
| Followed songs in Recently played | Not confirmed one by one |

---

### 2026-12-28 — the player disappeared (build 10)

- **Reported on build 8:** after skipping, a song change or locking, the full player and the mini bar were gone
  until a restart; picking another song showed a black screen. The lock-screen controls worked.
- **Reproduced in the simulator:** play the 10th song of a queue, then pick a song from a list. The page fills a
  new queue but keeps position 9, so there was no current song, while the page's own player stayed hidden.
- **Not reproduced:** the player going away from a skip or a lock alone. 25 song changes in the simulator, 7 of
  them in the background, never lost the song. A skip or a lock after such a pick would look the same.
- **Also found:** after two quick picks the page's hidden player stayed open and covered the page in black.
- **Fixed, simulator, signed out:** the same picks, two picks within 0.3–0.9 s, pause and play; and with taps:
  minimise, pick another song from the list, minimise, pause in the mini bar.
- Scripts and Swift checks pass; device build compiles.
- **iPhone 14 Pro, signed in, build 11, 2026-12-28:** the user reports everything looks great after being asked to
  skip 10 songs, pick songs from a list, let 3 end, and lock and unlock 5 times. No log was captured.

---

### 2026-12-28 — swiping back opened the player (build 11)

- **Reported on build 10:** minimise the player, open another page, swipe back: the full player opened.
- **Reproduced:** the third step back from two pages after a pick opened the player, and so did every one after it.
- **Fixed, simulator, signed out:** the same steps lead through the pages in order; with swipes: Explore, the
  song list, Home, with the mini bar staying. Picking a song after going back works.
- Scripts and Swift checks pass. **iPhone, 2026-12-28:** the user reports it works;
  no log was captured.

---

### 2026-12-29 — native for every song (build 12)

- **Reported on a throwaway copy (build 9012):** sound and lock screen moved to the next song, the bottom bar kept
  the old name. Fixed: native's song is the current one on every screen.
- **That copy on the iPhone:** 4 song changes with the app open, no interruption, 5 of 5 streams accepted. No
  change while locked was recorded.
- **Build 12, simulator, signed out, an album with audio only:** native starts by itself; song ends, next, previous,
  picks, two quick skips; the same locked; comments of native's song; reorder; repeat one; the queue's end
  with autoplay off; the last known song goes to the web player in 0.5 s, locked; Player: Web and back.
- **Forced failures:** at the start, during a song and for the next song, open and locked: the web player plays the
  same song from the same position. The page's process ended while locked: native played on for two songs and the
  page came back on return. Page and streams both gone: stops after 3 tries and shows paused.
- **Not tested there:** likes (signed out), lyrics (the album has none), calls, headphones.
- **iPhone:** not run yet (§5.3).

---

## 1. Install, page load, sign-in (Phase 1 — installed and in use; record rows)

| # | Step | Expected |
| --- | --- | --- |
| 1.1 | Open Onlymusic from home screen | Loads `music.youtube.com` dark, header below the status bar, no white flash. |
| 1.2 | Three-finger double tap | Diagnostics sheet opens. Scripts `adblock` v0.5.0, `background` v0.6.1, `music` v0.6.0, `player` v0.1.0, `ui-cleanup` v0.1.0 all green; content rules `active (8 rules)`. |
| 1.3 | Scroll home | No “Open in app” / “Get the app” banner; no YTM promo mealbar/background promo. Normal album/playlist cards remain. |
| 1.4 | Tap Sign in, complete Google login | Google account sheet/flow completes inside the app; returns to YouTube Music signed in. |
| 1.5 | Open Library / a playlist / search | Pages render and navigate inside the same web view; back gesture works. |
| 1.6 | Kill and relaunch the app | Still signed in; library loads. |
| 1.7 | Tap an `Open in app` style link if one slips through, or inspect via Web Inspector | No hand-off to the native YouTube Music app / App Store; logs show `cancelled <scheme> navigation` or `blocked external host …`. |
| 1.8 | Web Inspector console | `window.__onlymusic` exists (`version`, `getState()`), `window.__onlymusicBg`, `window.__onlymusicAds`, `window.__onlymusicCleanup` exist; `window.__onlymusic.hasPlayerApi()` is `true` once a track is playing. |

## 2. Background playback and lock-screen remote (Phase 2)

Run with Console.app or `log stream` open on process `Onlymusic` (see SETUP.md). Build 6 passed the
short check in pass 5; the rows below are not recorded one by one.

| # | Step | Expected | Log / diagnostics evidence |
| --- | --- | --- | --- |
| 2.1 | Play a song; lock the screen | Audio continues without a gap; lockscreen shows artwork, title, artist, progress | `willResignActive: session=… options=exclusive live=exclusive … leaveForeground -> true`; `didEnterBackground: session=… live=exclusive … task=true`; `remote-control: installed (web fallback) exclusive=1`; `now playing: published title=… state=playing`; no `audio interruption began` / `exclusive session re-asserted` / mixable lines during the lock transition |
| 2.2 | On lock screen press pause, then play | Audio pauses; Now Playing shows paused; play resumes | `remote-control: pause received (web fallback)` / `-> handled`; pause sticks (no auto-resume) |
| 2.3 | Scrub the lock-screen progress bar | Playback seeks; elapsed updates | `remote-control: seek(…) -> handled` |
| 2.4 | Press next, then previous on lock screen | Track changes; metadata/artwork updates | `remote-control: next received (web fallback)` + `music: remote next`; `now playing: published` with new title |
| 2.5 | Let 2–3 queued tracks auto-advance while locked | Audio keeps playing across boundaries; no stop at track end; lockscreen metadata follows | no long gap in resume retries; `now playing: published` changes title |
| 2.6 | Unlock after ≥10 s of locked playback | App returns; web player clock matches what was heard; playback continues without a gap | `didBecomeActive (enterForeground, playing=true, session=… live=exclusive …)`; session is not deactivated while playing; deactivation happens only if idle |
| 2.7 | Lock, then immediately pause from Dynamic Island / Control Center (< 1 s) | Pause sticks; does not get undone by the transition window | `skip:user-paused` style logs; `remote-control: pause received` |
| 2.8 | Play, lock, call the phone (or trigger Siri), end the call | Playback resumes if the system grants `.shouldResume` | `audio interruption ended; shouldResume=true`; `resumed after audio interruption` |
| 2.9 | Listen for 30+ minutes locked (or leave a queue running) | No “Are you there?” pause; no ghost-playing (UI playing but silent); session survives | no `stalled: video reports playing` loop left unresolved; `music: auto-continued` if a prompt appeared |
| 2.10 | Background for 2+ minutes, then return | App not killed; playback state intact | background task held ~28 s then audio background mode keeps app alive |

YTM-specific things to verify while debugging §2:

- The web `<video>` is still the audible element (Web Inspector: `document.querySelector('video').paused`).
- `window.__onlymusic.getState()` returns `title`/`artist` from `playerApi.getVideoData()`. If the
  lock-screen title is empty but audio plays, the metadata extraction in
  `nowPlaying()` in `music.js` needs a selector update (see USERSCRIPTS §3).
- Background resume must find the player even while the page renders the “Are you there?” prompt.

## 3. Ad blocking on the free account (Phase 3)

Use a mix that reliably triggers ads on a free account: a few popular tracks, an album/playlist
with multiple tracks, and a radio/mix (auto-advance).

| # | Step | Expected | Evidence |
| --- | --- | --- | --- |
| 3.1 | Play a playlist/radio for 3–5 tracks | No audio ad, no video ad, no ad countdown; track starts directly | Diagnostics `adblock` stats `pruned`/`blocked` increase; `stats: pruned=… blocked=… dismissed=…` logs |
| 3.2 | Web Inspector → Network → filter `player` while a track starts | Player response reaching the player has no `adPlacements` / `playerAds` / `adSlots` / `adBreakHeartbeatParams` (`window.__onlymusicAds.blocked`), whereas a raw request copy before pruning may contain them | record the key names seen for RESEARCH.md |
| 3.3 | Feed home/search/next responses | YTM promo/ad renderers are absent or hidden; normal cards still show | `FEED_AD_RENDERER_KEYS` hit stats |
| 3.4 | If an ad ever starts playing | App logs an ad state (fallback check), stays responsive; record track/ad | `getPresentingPlayerType() === 2` or `ad-showing`; check `ssai` stat |
| 3.5 | Anti-adblock / “still watching” prompt | Automatically dismissed or continued; playback carries on | `dismissed ad-block enforcement dialog`, `auto-continued "still watching?" prompt`, `music: auto-continued …` |
| 3.6 | Track auto-advance on a free account | After the last track, YTM radio continues; no prompt stops it | `music: track: "…"` debug logs |

If no ad is ever served during the test, say so in the result: the response-pruning path is then
verified only by the harness (`adblock.test.mjs`) and by inspecting a raw player response. Try a
different network/account/time or a known ad-heavy track before concluding.

## 4. Cleanup and polish (Phase 4)

| # | Step | Expected |
| --- | --- | --- |
| 4.1 | Browse home, explore, library, search | No promo mealbar / background promo / guide sign-in promo; no “Get YouTube Music Premium” guide entry |
| 4.2 | Visible CTA labels are hidden only when the whole label matches | A playlist/song named “Open in app” or “Playlist” is not hidden; search/menu/sign-in buttons still work |
| 4.3 | Reload from diagnostics | Page reloads, still signed in, scripts reinstall (diagnostics install count increments) |
| 4.4 | Copy diagnostics | Plain-text snapshot copies; includes versions, URLs, stats, last logs |
| 4.5 | Sleep timer (once implemented) | Pauses playback at the chosen time (within ~1 s) and can be cancelled |

## 5. Native AVPlayer / gapless (Phase 5)

### 5.1 N0: native stream test (build 2)

Play a track, open diagnostics (three-finger double tap) and tap **Test current track**. Results are
not saved: tap Copy diagnostics **before closing the app**.

| # | Step | Expected / record |
| --- | --- | --- |
| N0.1 | Home Wi-Fi, VPN off: 5 tracks, at least 3 audio-only and 1 music video | `page:` and `app:` lines for each; `type=MUSIC_VIDEO_TYPE_ATV` is audio-only |
| N0.2 | Cellular, VPN off: 2 tracks | As above, `cellular=1` |
| N0.3 | Next day, home Wi-Fi: 2 tracks | As above |
| N0.4 | Play a song, run a test, close the sheet, lock | Playback continues through the test and the lock, no gap |
| N0.5 | Tap the button with nothing loaded | "No track is loaded", or a result if YouTube Music restored one |

Read the results with the decision table in [NATIVE_AUDIO.md](NATIVE_AUDIO.md) §5.1.

Results so far, 2026-12-26 (N0.1, 2 of 5): two audio-only songs, home Wi-Fi, IPv6: `app: result=ok`
in 5 of 5 requests, no ads; page ciphered with ads.

### 5.2 N1: play one track natively (builds 5–11)

Replaced by §5.3 in build 12. Diagnostics sheet → "Play this track natively". Each start also adds a stream-test line, so these
runs count towards N0.1–N0.3.

Build 3, iPhone, 2026-12-26, home Wi-Fi IPv6: stream found 3 of 3 times (one song), but native paused
within a second (stray command through the page) and the page's play button went back to web. Fixed in
build 4.

Build 6, iPhone, 2026-12-26: N1.1 and playing a real track natively pass (user, no log captured).
N1.4–N1.6 are still open.

| # | Check | Expected |
| --- | --- | --- |
| N1.1 | **Web playback only:** play, lock | No gap, controls as before (do this first) |
| N1.2a | Start natively, wait 10 s | Keeps playing; the log shows any ignored command |
| N1.2b | Close diagnostics, press the page's button twice | Pauses, then resumes; owner stays `native`. The log may show `page paused again after N more tries`, never `the page would not pause` |
| N1.2c | "Return to web player", then lock | Same position within about 1 s, never two sounds at once, no gap |
| N1.3 | Lock during native playback; pause, play, seek | No gap. Buttons work at once; time and artwork are right within about 10 s |
| N1.4 | Next on the lock screen; let a track end while locked | The web player continues with the next track |
| N1.5 | Remove headphones; take a call | Paused and stays paused; resumes after the call |
| N1.7 | Start natively during a song | Pause button within about a second; bar and time move. Diagnostics: `Player bar: connected` |
| N1.8 | Pause and play in the full and the mini player; tap and drag the bar, playing and paused | Native follows; the bar doesn't jump back; paused stays paused; owner stays `native` |
| N1.9 | Open Control Center, then lock | Native's position and a pause button; pause, play and seek work; no `audio session restored` in the log |
| N1.10 | Lock for a minute, unlock; then return to web, next, track end | The page shows native's position; the web player is audible afterwards |
| N1.6 | 5 different tracks, 2 on cellular, 2 the next day | Note any `result=bot` |

### 5.3 Native for every song (build 12)

Copy the diagnostics after each group.

| # | Check | Expected |
| --- | --- | --- |
| N2.1 | Play 10 songs, at least 5 of them locked | No stop. Bar, full player, queue and lock screen show the song that is heard; short gaps |
| N2.2 | Like a song after a song change; open its lyrics | Right song in both |
| N2.3 | Next, previous, pause, seek; in the app and on the lock screen | Works at once |
| N2.4 | Pick songs in the page and in the queue; reorder; repeat one | Native plays them; the page stays silent |
| N2.5 | Headphones out; a call | Paused; resumes after the call |
| N2.6 | Airplane mode during a song | The web player takes over or the player shows paused; no endless loop |
| N2.7 | Player: Web, restart the app | Still web. Back to Native: takes over within a few seconds |

`ONLYMUSIC_NATIVE_FAIL=start`, `play` or `next` (Debug, launch environment) makes the start, the playing song after
8 s, or every later stream fail.

### 5.4 Later milestones

Use the acceptance table in [NATIVE_AUDIO.md](NATIVE_AUDIO.md) §5 (N0–N5). Baseline rule: any
failure in a native milestone must land back on web playback at the same position with lock-screen
controls still working.

---

## Harness reference

```bash
node scripts/tests/adblock.test.mjs Onlymusic/Scripts/adblock.js
node scripts/tests/background.test.mjs Onlymusic/Scripts/background.js   # ~25 s
node scripts/tests/background-races.test.mjs Onlymusic/Scripts/background.js  # fake clock
node scripts/tests/music.test.mjs Onlymusic/Scripts/music.js               # ~3 s
node scripts/tests/player.test.mjs Onlymusic/Scripts/player.js
node scripts/tests/ui-cleanup.test.mjs Onlymusic/Scripts/ui-cleanup.js
scripts/test-scripts.sh   # all of these, plus the Swift checks in scripts/tests/swift-checks
```

- `background.test.mjs` and `adblock.test.mjs` are Onlyu’s harnesses with the bridge/global names
  updated to `onlymusic`.
- `music.test.mjs` covers playerApi transport, remote next/previous, “Are you there?” click and
  state reporting; it uses fake timers via real short waits and exits explicitly.
- `player.test.mjs` covers the snapshot, missing page parts, every action, menus, lyrics and comments, with a
  fake clock and made-up songs in the page's real shapes.
- `ui-cleanup.test.mjs` covers style injection, forced dark, label-based hiding and idempotence.

Test harnesses run in Node with hand-written DOM stubs; they verify script logic, not WebKit
behaviour. Device checks in §1–§4 are authoritative.
