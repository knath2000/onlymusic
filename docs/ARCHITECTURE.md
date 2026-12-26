# Architecture

Onlymusic is a **web-native wrapper** for YouTube Music: `music.youtube.com`'s mobile web app is the entire product UI, and Swift provides only what the page cannot do on its own (background audio, lock-screen ownership, ad-response pruning, diagnostics). v0.1 is a single-web-view shell; native AVPlayer/gapless is designed in [NATIVE_AUDIO.md](NATIVE_AUDIO.md) as a later phase that plugs into the same shell.

## 1. Component overview

```
┌──────────────────────────────── Onlymusic.app ────────────────────────────────┐
│ OnlymusicApp                                                                  │
│  └─ PlaybackAudioSession.configure()      non-mixable playback, inactive       │
│  └─ ContentView ─ WebViewContainer ─ BrowserController                         │
│                                                                               │
│ BrowserController (@MainActor, NSObject)                                      │
│  ├─ owns rootView + single WKWebView (music.youtube.com)                       │
│  ├─ WKNavigationDelegate   http(s)/about/blob/data in-app; cancels other       │
│  │                         schemes and App Store / Play Store "get app" hosts  │
│  ├─ WKUIDelegate           sign-in / target=_blank popups load in same web view│
│  ├─ WKScriptMessageHandler bridge name "onlymusic" (WeakScriptMessageHandler)  │
│  ├─ ContentRuleStore       compiles bundled adblock-rules.json → WKContentRuleList │
│  ├─ ScriptLoader           bundles Scripts/*.js into WKUserScripts (fixed order)│
│  ├─ BackgroundPlaybackKeeper   background task, resume bursts, audio session    │
│  │   └─ WebFallbackRemoteControl  MPRemoteCommandCenter + MPNowPlayingInfoCenter │
│  └─ DiagnosticsStore / DiagnosticsView  hidden three-finger double-tap sheet   │
│                                                                               │
│ WKWebView  ──loads──►  https://music.youtube.com/                             │
│   configuration: websiteDataStore=.default(), allowsInlineMediaPlayback,       │
│     mediaTypesRequiringUserActionForPlayback=[], PiP allowed, default UA       │
│   injected in page world:                                                      │
│     documentStart: adblock.js → background.js → music.js (top frame)           │
│     documentEnd:   ui-cleanup.js                                               │
└───────────────────────────────────────────────────────────────────────────────┘
```

## 2. Why each piece is where it is

| Concern | Owner | Why |
| --- | --- | --- |
| Home, search, library, playlists, queue, lyrics, sign-in | YouTube Music mobile web app | Zero UI work; account data and recommendations come for free; YTM already has a persistent player bar and queue, so no miniplayer/watch page is needed. |
| Streaming (SABR, UMP, PoToken, signatures) | YouTube Music web player (`WEB_REMIX`) | The page has the tokens and player JS. A third-party extractor cannot keep up; native AVPlayer is deferred to a later phase with web fallback. |
| No player ads | `adblock.js` (player/feed response pruning) + `adblock-rules.json` + fallback dismissals | The player only schedules ads when its response contains ad fields. Pruning before the player reads the response removes the ad break at the source; host rules and DOM cleanup are supporting layers. |
| Background audio | `PlaybackAudioSession` + `BackgroundPlaybackKeeper` + `background.js` | WebKit needs the `.playback` session and `audio` background mode; the page must believe it is visible; native undoes the system transition pauses while the app is leaving. |
| Lock-screen controls, artwork, progress | `WebFallbackRemoteControl` + `music.js` | Only an exclusive (non-mixable) session can own Now Playing. Metadata, artwork and progress are republished when they change; remote commands are forwarded to the page. |
| “Are you there?” / still-listening prompts, idle timer | `music.js` | YTM pauses long sessions with `ytmusic-you-there-renderer`; clicking its affirmative button and refreshing `window._lact` keeps long background sessions alive. |
| YTM promo banners / “Open in app” | `ui-cleanup.js` | Hide promo renderers and app hand-off links; force dark. |
| Native AVPlayer / gapless | **not in v0.1** | Planned as a separate playback owner; integration points are listed in §8 and [NATIVE_AUDIO.md](NATIVE_AUDIO.md). |

## 3. Web-view configuration (fixed decisions)

All configuration lives in `Onlymusic/Web/WebViewConfigurationBuilder.swift`.

| Setting | Value | Reason |
| --- | --- | --- |
| `websiteDataStore` | `.default()` | Persistent Google login, library and history across launches. |
| `allowsInlineMediaPlayback` | `true` | Inline playback instead of auto-fullscreen. |
| `mediaTypesRequiringUserActionForPlayback` | `[]` | Scripts must call `play()` without a user gesture (autoplay, background resume, remote play). |
| `allowsPictureInPictureMediaPlayback` | `true` | Music videos can hand off to the system PiP player. |
| User agent | left at default | Google refuses sign-in from web views that identify as embedded apps; do **not** set `applicationNameForUserAgent`. |
| `allowsBackForwardNavigationGestures` | `true` | Native-feeling back/forward. |
| Custom `WKURLSchemeHandler` | none | WKWebView cannot intercept `https`; ad blocking happens in JS + content rules. |
| Injected JS world | page world | Must patch the page's own `fetch`, `XMLHttpRequest`, `JSON`, `ytInitialPlayerResponse`, player API. |
| Private API | none | Onlyu's private AV1 hardware-decode policy is video-only and not used here. |

**Layout (v0.1).** `ContentView` puts the web view inside the top and bottom safe areas and ignores only the horizontal edges, with a black background behind the status bar. YTM's mobile page assumes browser chrome below the status bar and does not pad its header, so starting below the top inset keeps its header clear of the Dynamic Island; the bottom inset keeps its player bar above the home indicator.

**Navigation policy.** `BrowserController` keeps `http`, `https`, `about`, `blob`, `data` in the web view. Other schemes (`youtube://`, `googlechrome://`, `intent://`, App Store deep links) are cancelled and logged. Hosts `apps.apple.com`, `itunes.apple.com`, `play.google.com` are blocked because they are “get the app” hand-offs. `target=_blank`/`window.open` popups are loaded in the same web view (this is how Google sign-in completes); `about:blank` popups are ignored.

## 4. Injected script modules

Scripts are plain `.js` files in `Onlymusic/Scripts/`, copied into the bundle as resources, and turned into `WKUserScript`s by `ScriptLoader` in this fixed order:

| Order | File | Injection time | Frames | Purpose |
| --- | --- | --- | --- | --- |
| 1 | `adblock.js` v0.5.0 | document start | all | Hook `fetch`/XHR/`JSON.parse`/`ytInitialPlayerResponse`/`ytInitialData`; prune ad keys from player/feed/next responses; dismiss enforcement and still-watching prompts; report prune counters. Host-gated to `youtube.com` (includes `music.youtube.com`). |
| 2 | `background.js` v0.6.0 | document start | all | Visibility spoof, swallowed lifecycle events, 3 s transition window, pause net, stall watchdog, audio-interruption gating; exposes `window.__onlymusicBg` (top YouTube frame only). Forked from Onlyu with namespace rename only. |
| 3 | `music.js` v0.4.1 | document start | top frame only | YTM glue: player transport on `window.__onlymusic` (playerApi first, video/DOM fallback), `remoteNext`/`remotePrevious`, affirmative-click for “Are you there?”/still-listening prompts, `_lact` heartbeat every 60 s, throttled player state diagnostics. Only acts on `music.youtube.com`. |
| 4 | `ui-cleanup.js` v0.1.0 | document end | all | CSS-hide YTM promo/upsell/install renderers and leftover ad containers; hide short CTA links/buttons by whole-label match (“Open in app”, “Get YouTube Music Premium”); force `<html dark>`. Only acts on `music.youtube.com`. |

Rules for every module:

- **Idempotent guard** on a namespaced global (`window.__onlymusicAds`, `window.__onlymusicBg`, `window.__onlymusic`, `window.__onlymusicCleanup`).
- **Version constant** and a `scriptInstalled` bridge message at the end of the IIFE.
- **Fail soft**: a broken script must never stop playback; wrap optional work in `try/catch`.
- **No external network calls** from scripts except to the `onlymusic` bridge.
- **No remote code loading.**

Specs: [USERSCRIPTS.md](USERSCRIPTS.md).

## 5. JS ⇄ Swift bridge protocol

Channel: `window.webkit.messageHandlers.onlymusic.postMessage(payload)`.
Payloads are plain objects with a `type` string. Unknown types decode to `.unknown` and are ignored in behaviour (logged once).

### Page → native

| `type` | Payload | When | Used by |
| --- | --- | --- | --- |
| `scriptInstalled` | `{ script, version }` | End of each module’s IIFE | Diagnostics |
| `log` | `{ script, level, message }` | Milestones and errors only | `os_log` / diagnostics |
| `navigation` | `{ url }` | Origin + pathname + search changed | Diagnostics |
| `player` | `{ event: "playing" \| "paused" \| "videoChanged", videoId, title, artist, currentTime, duration, rate }` | `music.js` state reporter on change | Diagnostics (os_log debug) |
| `pagePlaying` | `{ videoId, untouched }` | `music.js`, when the page starts playing during native playback | `untouched` (its play button): native plays or pauses. Otherwise the page gets the sound back |
| `nativeCommand` | `{ action, time }` | `music.js`, when a media button reaches the page during native playback | `NativePlayback` performs it |
| `stats` | `{ script, pruned, blocked, dismissed, ssai }` | `adblock.js` counters changed (throttled 1.2 s) | Diagnostics |

### Native → page

Native drives the page only through namespaced globals:

- `window.__onlymusicBg.*`: `leaveForeground()`, `enterForeground()`, `resume()`, `isPlaying()`, `resumeAfterInterruption()`, `remotePause()`, `remotePlay()`, `remoteToggle()`, `remoteSeek(t)`.
- `window.__onlymusic.*`: `play()`, `pause()`, `seek(t)`, `next()`, `previous()`, `remoteNext()`, `remotePrevious()`, `getState()`, `hasPlayerApi()`, `streamProbe()`.

`music.js` uses `ytmusic-player.playerApi` first (fallback `#movie_player`), then the `<video>` element. If none of the API names exist, `next()`/`previous()` click YTM's real `.next-button`/`.previous-button` or exact `aria-label` buttons. This is deliberate: YouTube Music is replacing `ytmusic-player-bar` with “Wiz” miniplayer components, so no core feature depends on the player-bar DOM.

### Message handling rules

- Handle on the main actor; decode with `JSONSerialization`/typed structs; never trust payload shapes blindly.
- Log media state at debug level only.

## 6. Content rule list

`Onlymusic/Resources/adblock-rules.json` is an array of WebKit content-blocker rules, compiled/cached by `ContentRuleStore` (`onlymusic-adblock-rules-v1`) and added before the first page load.

- v1 rules only `block` unambiguous ad hosts/paths: `doubleclick.net`, `googlesyndication.com`, `googleadservices.com`, `adservice.google.*`, `youtube.com/pagead/`, `/api/stats/ads`, `/get_midroll_info`, `/ptracking`. Never block `googlevideo.com` or `youtubei` broadly: legitimate playback and API traffic use them.
- CSS/DOM hiding stays in `ui-cleanup.js` so selectors can change without rebuilding the rule list.
- Bump the identifier suffix (`-v2`) whenever the JSON changes; the store returns the previously compiled list for an existing identifier.

## 7. Background playback and lock screen

### `PlaybackAudioSession`

- `UIBackgroundModes = [audio]` in `Config/Info.plist`.
- One stable category: `.playback` / `.moviePlayback` **without** `.mixWithOthers`, configured at launch while inactive. WebKit activates the shared session when media starts; no lock-time category upgrade/flip.
- `activate()` re-applies that same category only if it drifted (e.g. media-services reset) and calls `setActive(true)`. Never falls back to a different category.
- `deactivateIfIdle()` 10 s after returning from the background, **only when nothing has played** (`.notifyOthersOnDeactivation`). Never deactivate/re-categorize while WebKit is rendering audio: that interrupts the pipeline (video stays `paused=false` but audio goes silent ~1 s).

### `BackgroundPlaybackKeeper`

| Notification | Action |
| --- | --- |
| `willResignActive` | Do not touch the audio session; `__onlymusicBg.leaveForeground()` (snapshots whether playback was running); `WebFallbackRemoteControl.install()` if a track is loaded, playing or paused. |
| `didEnterBackground` | No audio-session call; begin the `Onlymusic.KeepPlaying` background task (up to 28 s); `__onlymusicBg.resume()` immediately and every 150 ms for 20 attempts (skipped during an interruption). |
| `willEnterForeground` | Cancel the resume loop, end the background task. |
| `didBecomeActive` | Uninstall remote control, `__onlymusicBg.enterForeground()`. After a real trip to the background, release the session only once nothing has played for 10 s. |
| `interruption .began` | `__onlymusicBg.setInterruptionActive(true)`, which stands the resume paths down and returns whether to resume later. |
| `interruption .ended` | Waits for `.began` to finish; clears the flag; if `.shouldResume`, re-activates the session and, if wanted, `resumeAfterInterruption()`. |
| route change | `.oldDeviceUnavailable` from headphones, Bluetooth, car or USB audio → `__onlymusicBg.outputLost()` (pause and stay paused). |
| media-services reset | Re-apply the category; activate only if music was meant to be playing. |

All notifications and background-task expirations are handled synchronously on the main actor. A transition counter is bumped on every resign/active event, and async work from an older one stops (a quick Control Center peek cannot leave the lock-screen controls installed in the foreground).

Page side (`background.js`): visibility spoof; lifecycle events swallowed; 3 s transition window (replayed at once for 1.6 s, then only after a 250 ms settle so an interruption can arrive first); self-heal and stall watchdog; real pauses (tap, lock screen, lost output, interruption) are never undone.

### `WebFallbackRemoteControl`

- **Install** when leaving the foreground with a track loaded. `MPRemoteCommandCenter` targets are added once and re-added only on a track change or every 10 s (new ones before old ones are removed).
- **Refresh:** reads the page every 1 s while playing and 5 s while paused; publishes only when track, state, rate or artwork changes, elapsed drifts by more than 1.5 s, or on the 10 s safety check. Artwork belongs to one video ID and is retried up to 3 times.
- **Remote commands**: play/pause/toggle/seek → `__onlymusicBg.remote*` (play and seek go through `playerApi`); next/previous → `remoteSkip()` then `__onlymusic.remoteNext()/remotePrevious()`.
- **`TrackAdvanceGuard`:** while locked and meant to be playing, holds a short background task when a track is about to end or is buffering. Stuck for 5 s → `play()` once, then `next()` once, then stop. Inactive after a user pause, lost output, interruption or the end of the queue.
- **Uninstall** on foreground return: remove targets, clear Now Playing and artwork.

### Page recovery and navigation

- Web content process terminated → `PageRecovery` reloads the track, seeks to the last position (reported every 5 s by `music.js`) and plays only if it was playing; if iOS refuses, the page is paused.
- Nothing loaded and the load fails → `OfflineView` with Retry, retried automatically by `NWPathMonitor`.
- YouTube and Google sign-in/consent hosts stay in the web view; other tapped links and popups open in `SFSafariViewController`. Tapped cross-host internal links are loaded by the app so iOS does not hand them to the native app.

Device findings inherited from Onlyu (same audio stack, same iOS): a mixable session receives no remote commands; lock/background can produce multiple WebKit pauses up to ~1.5 s after `willResignActive` (hence the 3 s transition window); holding the background task ~28 s is needed for WebKit's background audio to take over; a stall watchdog is needed for ghost-playing. The earlier lock-time exclusive upgrade + 500 ms re-assert was **removed after the 2026-12-22 device finding**: switching category on WebKit's active session caused an `AVAudioSession` interruption and an audible ~1 s gap while the element still reported `paused=false`. Keeping one non-mixable session from launch fixed it (verified on device; see RESEARCH §4 and TESTING pass 2).

### YTM-specific background hooks

- `music.js` answers idle prompts only (`ytmusic-you-there-renderer`, or a confirm dialog with idle wording; whole-label match) and refreshes `window._lact` every 60 s.
- `music.js` transport uses the player API rather than button selectors for play/pause/seek/next/previous.

## 8. Native AVPlayer / gapless integration points

N1 is built (`Playback/NativePlayback.swift`, started only from the diagnostics sheet). While it owns
playback, `BackgroundPlaybackKeeper` installs no web lock-screen controls and doesn't release the
audio session. The points below are the contract for it and later milestones.

Not implemented in v0.1. Full design: [NATIVE_AUDIO.md](NATIVE_AUDIO.md). The hooks that exist now so the native phase can be added incrementally:

- **Audio session**: the single non-mixable playback category is set at launch and shared by WebKit and any future native player owner. `PlaybackAudioSession.activateExclusive()` is an alias of `activate()` (no mode switch). `BackgroundPlaybackKeeper` should call into the native coordinator on `willResignActive` (latch/leave), `didEnterBackground`, `didBecomeActive` (hand-back), and interruptions, instead of unconditionally installing `WebFallbackRemoteControl`.
- **Remote commands / Now Playing**: exactly one owner at a time. A `NativePlaybackCoordinator` exposes `ownsPlayback`; `WebFallbackRemoteControl` declines installs/commands while the native owner is active, and the native player installs its own `MPRemoteCommandCenter` targets when it takes over.
- **Page cooperation**: the web player must yield when native takes the audio: `music.js` (or a new `native-audio.js`) exposes `yieldToNative`/`resumeFromNative` and reports the web clock so native can seek to the same position before unmuting. `background.js` already stands down when `window.__onlymusicHandoff.active()` returns true (the hook was kept from Onlyu).
- **Browse stays web**: YTM's UI remains the source of truth for what should play; native playback mirrors or takes ownership of the audio stream resolved for the same track IDs. Native must fall back to the web player on any failure.
- **File layout when implemented**: `Onlymusic/Playback/` (`NativePlaybackCoordinator.swift`, `MusicStreamResolver.swift`, `NativeQueuePlayer.swift`, `NativeRemoteControl.swift`) and `Onlymusic/Scripts/native-audio.js`; register only the JS module in `ScriptLoader.modules`.

## 9. Data that survives app updates

Cookies/storage in `.default()` data store keep Google sign-in, library, history and YTM preferences. There is no native queue or settings store yet (YTM's own queue is used). Diagnostics is in-memory only. Sleep timer and any user settings would live in `Application Support/Onlymusic/` as JSON, following Onlyu's `QueueStore` pattern.

## 10. Repository map

```
Onlymusic/App/OnlymusicApp.swift            @main; configures audio session
Onlymusic/App/ContentView.swift             single web view + diagnostics sheet
Onlymusic/App/BrowserModel.swift            owns DiagnosticsStore + BrowserController
Onlymusic/App/PlaybackAudioSession.swift    single stable non-mixable playback session
Onlymusic/App/BackgroundPlaybackKeeper.swift notification-driven background lifecycle
Onlymusic/App/WebFallbackRemoteControl.swift lock-screen/Now Playing owner for web playback
Onlymusic/App/RemoteCommandTargets.swift     lock-screen buttons, shared by the web and native owners
Onlymusic/Web/BrowserController.swift       single web view, navigation policy, bridge handler, gesture
Onlymusic/Web/WebViewContainer.swift        SwiftUI UIViewRepresentable wrapper hosting BrowserController.rootView
Onlymusic/Web/WebViewConfigurationBuilder.swift  fixed WKWebView configuration
Onlymusic/Web/ScriptLoader.swift            module order + WKUserScript creation
Onlymusic/Web/ContentRuleStore.swift        compile/cache adblock-rules.json
Onlymusic/Playback/StreamProbe.swift        native stream test (diagnostics only, NATIVE_AUDIO §5.1)
Onlymusic/Playback/NativePlayback.swift     plays one track through AVPlayer on request (NATIVE_AUDIO §5.2)
Onlymusic/Playback/NativeButton.swift       tells a real play/pause press from a stray one
Onlymusic/Bridge/BridgeMessage.swift        typed page→native payloads
Onlymusic/Features/DiagnosticsStore.swift   ring buffer, script/stats state, snapshot
Onlymusic/Features/DiagnosticsView.swift    hidden diagnostics sheet
Onlymusic/Support/Log.swift                 os_log categories (com.knath88.onlymusic)
Onlymusic/Scripts/adblock.js, background.js, music.js, ui-cleanup.js
Onlymusic/Resources/adblock-rules.json
```
