# Plan

## Goal

A personal iPhone app, **Onlymusic**, that plays YouTube Music (`music.youtube.com`) inside a
native shell with:

- background playback (screen lock / app switch) that survives auto-advance across tracks;
- no ads on a free Google account (audio/pre-roll ads and promo surfaces);
- lock-screen / Control Center play, pause, seek, next, previous, artwork and progress;
- normal Google sign-in with library, playlists, history and recommendations intact;
- a path to native `AVPlayer` / gapless playback that falls back to the web player on failure.

Non-goals for v1: rebuilding any YouTube Music UI, video/shorts support, downloads, App Store
distribution, supporting Android.

## Environment (recorded 2026-12-22)

| Item | Value |
| --- | --- |
| Mac | macOS 27.4, Xcode 27.3, Swift 6.4.4, Node 26.13.1 |
| iPhone | “Kayla’s iPhone” — iPhone 14 Pro, UDID `00008120-000A75340AC0201E`, iOS 27.4, paired |
| Signing team | `ZF7B8XHJ8P` — “Kayla Nath (Personal Team)”, free provisioning |
| Bundle identifier | `com.knath88.onlymusic` (new; counts toward the 3-active-apps free-team limit) |
| Project | `Onlymusic.xcodeproj`, scheme `Onlymusic`, shared scheme |
| Min iOS | 17.0 |
| Test account | free (ad-supported) Google account |
| Donor project | `../onlyu` (Onlyu, video wrapper) |

## Decisions

- **D1 — Music only.** Onlymusic wraps `music.youtube.com`; Onlyu remains the video app.
- **D2 — Web-native for v0.1.** YouTube Music’s mobile web app is the UI and the streaming engine.
  No custom feed/search/player UI is built.
- **D3 — Single web view.** No watch web view, miniplayer, tab bar or native queue. YTM’s own
  persistent player bar, queue and navigation are used.
- **D4 — Default Safari-like user agent, `.default()` data store.** Required for Google sign-in.
  No private WebKit API (unlike Onlyu’s AV1 hardware policy, which is video-only).
- **D5 — Reuse Onlyu’s background recipe.** `PlaybackAudioSession`, `BackgroundPlaybackKeeper`,
  `WebFallbackRemoteControl` and `background.js` are forked; the native-handoff hooks are removed
  for now so the web path stands alone.
- **D6 — Ad blocking in JS first.** Prune ad fields from InnerTube responses (`adblock.js`),
  block unambiguous ad hosts (content rules), hide promo/upsell surfaces (`ui-cleanup.js`), and
  dismiss enforcement/idle prompts. Detect server-stitched ads but accept they cannot be removed.
- **D7 — Native AVPlayer/gapless is a separate owner (Phase 5).** Designed in
  [NATIVE_AUDIO.md](NATIVE_AUDIO.md); web playback remains default and fallback. Since build 2,
  v0.1 has a diagnostics-only stream test and, since build 3, one native track on request.
- **D8 — Personal sideload only.** Free Apple Personal Team, 7-day re-sign; no remote code; same
  ToS/account considerations as Onlyu.

## Phase 0 — Scaffold and donor port (done, v0.1.0 build 1)

- Create the synchronized-folder Xcode project `Onlymusic` (bundle `com.knath88.onlymusic`, team
  `ZF7B8XHJ8P`, display name `Onlymusic`), shared scheme, `Config/Info.plist` with
  `UIBackgroundModes: audio`, assets, build/install scripts, `.gitignore`.
- Fork from Onlyu into `Onlymusic/`: `PlaybackAudioSession`, `BackgroundPlaybackKeeper` (native
  handoff hooks removed), `WebFallbackRemoteControl` (YTM metadata, artwork, next/previous,
  optional native owner removed), `adblock.js` (+ YTM promo keys/prompts), `background.js`
  (namespace rename), `adblock-rules.json`, `ContentRuleStore`, `WeakScriptMessageHandler`,
  `AppInfo`, project/doc structure.
- New lean shell: `BrowserController` (single web view, navigation policy, bridge, diagnostics
  gesture), `WebViewConfigurationBuilder`, `ScriptLoader`, `BridgeMessage`, `DiagnosticsStore/View`,
  `BrowserModel`, `OnlymusicApp`, `ContentView`.
- New YTM scripts: `music.js` (playerApi transport, next/previous, “Are you there?” auto-continue,
  `_lact` heartbeat, state reporter) and `ui-cleanup.js` (promo/install CSS, label-based CTA hiding,
  forced dark).
- Harnesses: `adblock.test.mjs`, `background.test.mjs` (from Onlyu, renamed), new
  `music.test.mjs`, new `ui-cleanup.test.mjs`.
- Docs: README, ARCHITECTURE, NATIVE_AUDIO, PLAN, SETUP, TESTING, USERSCRIPTS, RESEARCH.

**Acceptance:** `scripts/build.sh` succeeds with no warnings in project code; `scripts/test-scripts.sh`
passes all four harnesses; the built app bundle contains `adblock.js`, `background.js`, `music.js`,
`ui-cleanup.js`, `adblock-rules.json`. Met on 2026-12-22.

## Phase 1 — Device setup, sign-in, page load

**Device pass 1 (2026-12-22):** built, signed and installed on Kayla’s iPhone as
`com.knath88.onlymusic` (profile `iOS Team Provisioning Profile: com.knath88.onlymusic`), opened
from the home screen and used successfully. User feedback: “Awesome job seems to work great so
far.” Open observation from the Mac-side launch: `devicectl` launch once surfaced the native
YouTube app with a “◀ Onlymusic” back button; watch for an automatic app hand-off on launch before
changing navigation policy (see TESTING.md device log).

1. Install on the paired iPhone (`ONLYMUSIC_LAUNCH=0 scripts/run-device.sh`), open from home
   screen, trust the developer certificate if prompted.
2. Confirm `music.youtube.com` home loads dark and below the status bar, no “Open in app” banners.
3. Sign in with the free Google account; verify library, playlists, search, queue.
4. Three-finger double tap: diagnostics shows all four scripts green with versions and content
   rules active.
5. Safari Web Inspector: confirm `window.__onlymusic`, `window.__onlymusicBg`,
   `window.__onlymusicAds`, `window.__onlymusicCleanup` and `ytmusic-player.playerApi`.

**Acceptance:** checklist in [TESTING.md](TESTING.md) §1 passes; login survives a relaunch.

## Phase 2 — Background audio and lock-screen remote

Already implemented in v0.1; this phase is device verification and YTM-specific fixes.
First device pass (2026-12-22) was positive; the detailed matrix below is still to be recorded.

1. Play a song, lock the screen; audio continues. Unlock; web player is in sync.
2. Lock-screen controls: play/pause, scrubber seek, next, previous; artwork/title/artist shown.
3. Let the queue auto-advance for 2–3 tracks while locked; ensure no stop at track boundaries.
4. Dynamic Island / Control Center pause shortly after locking; pause sticks (not undone).
5. Phone call / Siri interruption: resumes if system says `.shouldResume`.
6. Long session (30+ min): no “Are you there?” pause; `_lact` refreshed; no ghost playing.
7. Tune title/artist/artwork extraction if the 2026 Wiz miniplayer changes selectors (playerApi
   fallback should cover it; log lines start with `now playing: published` / `remote-control:`).

**Acceptance:** [TESTING.md](TESTING.md) §2 passes with logs showing exclusive session
(`live=exclusive`), remote commands handled and Now Playing published.

## Phase 3 — Ad blocking on a free account

Initial device use on the free account was positive (2026-12-22); the explicit ad-verification
and key-capture steps below are still to be recorded.

1. Log every `/youtubei/v1/player` / `/next` response that carries an ad to confirm current key
   names on YTM; update `PLAYER_AD_KEYS` / `FEED_AD_RENDERER_KEYS` and record evidence in
   RESEARCH.md.
2. Verify a playlist/radio with ads plays without audible ads; stats `pruned`/`blocked` increase.
3. Verify YTM promo renderers (mealbar, background promo, guide sign-in promo) are hidden/removed.
4. Fallback: if an ad ever starts, detect it (`getPresentingPlayerType() === 2` / `ad-showing`) and
   log/mute/skip; record SSAI sightings.
5. Confirm playback still auto-advances and no enforcement prompt remains.

**Acceptance:** [TESTING.md](TESTING.md) §3 passes on the free account for several tracks with
ads; diagnostics stats confirm pruning.

## Phase 4 — Polish

- App icon (done 2026-12-22, installed on device): neon red/gold music logo as the single
  1024×1024 opaque PNG in `Assets.xcassets/AppIcon.appiconset` (`AppIcon.png`, referenced from
  `Contents.json`, `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`). The source artwork has black
  margins, so it is cropped to the central 560×560 region around the frame (source centre
  ≈ 506, 514, source 1024×1024) and upscaled with Lanczos; the logo's neon frame then spans edge
  to edge and the iOS icon mask trims only the neon corners (no black border). Source artwork kept
  outside the repo at `../../Downloads/direction_3a_crimson_chrome.jpeg`.
- Sleep timer (5/10/15/30/45/60 min or end of track) in the diagnostics sheet or a small native
  control; calls `__onlymusic.pause()`.
- Reload / clear-cache diagnostics controls; copy diagnostics already present.
- YTM promo/upsell selectors tuned; maybe hide the “Get Music Premium” guide entry.
- Optional: long-press/context actions for transport (not required).

**Acceptance:** sleep timer pauses within 1 s of the target; reload preserves login.

## Phase 5 — Native AVPlayer / gapless (optional, in progress)

See [NATIVE_AUDIO.md](NATIVE_AUDIO.md) for components, stream facts and acceptance criteria.

- N0 resolver probe (diagnostics only). ✅ Build 2; streams found on the iPhone.
- N1 one track on request (`NativePlayback`) with web fallback. 🔶 Build 4 works on the iPhone; one known issue
  and some checks open (NATIVE_AUDIO.md §5.2, TESTING.md pass 4).
- N2 Stage A handoff that survives locked auto-advance (next track preloaded).
- N3 Stage B native-primary with YTM queue mirror and UI transport.
- N4 play-history reporting + Premium 256 kbps solver (optional).
- N5 crossfade and CarPlay/Siri (optional).

**Acceptance:** each milestone’s row in NATIVE_AUDIO.md §5; web fallback never worse than v0.1.

## Risks and maintenance

| Risk | Impact | Mitigation |
| --- | --- | --- |
| YouTube changes player response/ad format | Ads reappear or playback breaks | `adblock.js` tables at top; keep JS logs; fall back to DOM cleanup; record new key names in RESEARCH.md |
| YTM DOM redesign (Wiz miniplayer) | Now Playing metadata or next/prev selectors miss | playerApi + `<video>` first, DOM only fallback; transport calls guarded; test on device after YTM updates |
| YTM background/pause policy changes | Locked playback pauses or stops at track end | background/remote harnesses; device matrix; inspect `background.js` logs |
| Google sign-in challenge in WKWebView | Login fails | default UA, persistent store, same-device retry; no custom UA |
| Server-stitched ads (SSAI) | Audio ad cannot be pruned | detect/record; skip/mute fallback if possible; stay web for those tracks |
| Free-team expiry / 3-app limit | App stops launching after 7 days or displaces another app | re-run `run-device.sh` weekly; be aware Onlymusic is a fourth free-team app candidate |
| Native audio extraction drift (Phase 5) | Native path fails | Stage A uses page-resolved candidates; guest fallback; web fallback always enabled |

## Maintenance routine

- After any YouTube Music UI change: run the three-finger diagnostics; check scripts all installed,
  open Now Playing logs; update selector/key tables only where evidence shows a miss.
- After editing scripts: `scripts/test-scripts.sh`; after editing Swift: `scripts/build.sh`.
- After installing: run [TESTING.md](TESTING.md) §1–§3 on the free account.
