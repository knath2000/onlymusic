# Userscripts

Four plain-JS modules live in `Onlymusic/Scripts/` and are injected by `ScriptLoader` in the order
listed here. All modules:

- are IIFEs guarded by a namespaced global so re-injection is harmless;
- post `{ type: 'scriptInstalled', script, version }` over `window.webkit.messageHandlers.onlymusic`;
- wrap risky work in `try/catch` and never let a failure stop playback;
- make no external network calls and load no remote code.

Injected in the **page world**. The bridge handler `onlymusic` must be registered before the first
page load.

---

## 1. `adblock.js` v0.5.0

- **Injection:** document start, all frames.
- **Host gate:** `youtube.com` / `youtube-nocookie.com` / `youtu.be` (includes `music.youtube.com`).
  Non-YouTube frames only announce themselves.
- **Global:** `window.__onlymusicAds = { version, pruned, blocked, dismissed, ssai, adVideos }`.
  `adVideos` holds the last 20 video IDs whose player response listed ads (empty lists don't
  count); `music.js` `streamProbe()` reads it.

### 1.1 Layers

1. **Response pruning** — removes ad keys before YouTube’s player reads them.
   - `PLAYER_AD_KEYS = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams']`
   - `FEED_AD_RENDERER_KEYS` = Onlyu’s video/feed renderer list (`adSlotRenderer`,
     `promotedSparklesWebRenderer`, `promotedSparklesTextSearchRenderer`, `promotedVideoRenderer`,
     `compactPromotedVideoRenderer`, `displayAdRenderer`, `companionAdRenderer`,
     `carouselAdRenderer`, `brandVideoSingletonRenderer`, `brandVideoShelfRenderer`,
     `statementBannerRenderer`, `feedAdViewModel`, `searchPyvRenderer`) **plus** YTM candidates
     `backgroundPromoRenderer`, `headerPromoRenderer`, `mealbarPromoRenderer`, `promoRenderer`.
   - Also deletes `auxiliaryUi.messageRenderers.upsellDialogRenderer`; marks `serverStitchedAd`
     (SSAI) in `state.ssai` but cannot remove it.
   - `ENDPOINT_RE = /\/youtubei\/v1\/(player|next|browse|search|reel|guide)\b/` — covers YTM’s
     `/player`, `/next`, `/browse`, `/search`.
   - Hooks: `window.fetch` (returns a replacement `Response` with pruned body; strips
     `content-length`/`content-encoding`), `XMLHttpRequest` (legacy fallback; shadows
     `responseText`/`response`), `JSON.parse`, and `ytInitialPlayerResponse` / `ytInitialData`
     setters. Fast pre-check: `MARKER_RE` over the raw text.
2. **Enforcement / prompts** — DOM sweep (MutationObserver + SPA events, throttled 300 ms):
   - `ENFORCEMENT_SELECTOR = 'ytd-enforcement-message-view-model, ytmusic-enforcement-message-view-model'`
   - `PROMPT_SELECTOR` = `tp-yt-paper-dialog`, `ytd-mealbar-promo-renderer`,
     `ytm-mealbar-promo-renderer`, `ytm-promo-shelf-renderer`, `ytmusic-mealbar-promo-renderer`,
     `ytmusic-promo-shelf-renderer`, `ytmusic-popup-container tp-yt-paper-dialog`; removes the
     dialog when its text matches `PROMPT_TEXT_RE`.
   - `CONFIRM_DIALOG_SELECTOR = 'yt-confirm-dialog-renderer, ytd-confirm-dialog-renderer'`; only for
     dialogs with idle wording, clicks a button whose text or `aria-label` matches
     `yes|continue|continue watching|keep watching`. No fallback click, no removal. Skipped on
     `music.youtube.com`, where `music.js` owns idle prompts.
3. **Stats** — `{ type:'stats', script:'adblock', pruned, blocked, dismissed, ssai }` posted at
   most once per 1.2 s (leading + trailing throttle). `pruned` = responses changed, `blocked` = keys
   removed in total.

### 1.2 YTM notes

- The same `WEB_REMIX` player response (`/youtubei/v1/player`) feeds YTM’s audio player; pruning
  `adPlacements`/`playerAds`/`adSlots` removes scheduled audio ads.
- Free-account ad formats and renderer names change. The tables at the top of the file are the only
  place to edit; record new keys in [RESEARCH.md](RESEARCH.md).
- If an ad still plays, the Phase 3 fallback is an ad-state detector (on the `playerApi`:
  `getPresentingPlayerType() === 2`, or `.ad-showing`/`.ad-interrupting` classes) with mute/skip.
  Not implemented in v0.1.

### 1.3 Failure modes

- A frozen/immutable response object → pruning skipped, page runs normally.
- Streamed/chunked fetch bodies not handled beyond `response.clone().text()`; if YTM switches an
  endpoint to streaming, extend the fetch hook.
- SSAI cannot be removed; `ssai` is reported in stats.

---

## 2. `background.js` v0.6.1

- **Injection:** document start, all frames; only acts in the top YouTube frame.
- **Global:** `window.__onlymusicBg`. Forked from Onlyu with the namespace/bridge renamed; the
  transition constants are unchanged from Onlyu; v0.6 adds the rules under "Real pauses".

### 2.1 Behaviour

- **Visibility spoof:** `document.hidden`, `webkitHidden`, `visibilityState`, `hasFocus()` always
  report visible/focused; `visibilitychange`, `webkitvisibilitychange`, `pagehide`, `blur`, `freeze`
  are swallowed in the capture phase on document/window.
- **Transition window:** pauses within 3 s after `leaveForeground()` (and up to 3.5 s before it when
  not caused by an in-page interaction) are treated as WebKit/system pauses and undone; later
  pauses are user pauses and respected.
- **Pause net:** capture-phase `pause` listener calls `play()` on the media element if the pause is
  a transition pause, unless an audio interruption is active.
- **Audio interruption gating (`setInterruptionActive`):** while a real `AVAudioSession`
  interruption (call, Siri, other audio) is active, pause-net, self-heal, stall kicks and native
  `resume()` stand down. The flag survives resign/return; it is cleared by `.ended`,
  `remotePlay()`, returning with audio playing, or a tap on play.
- **Real pauses:** a pause within 300 ms after a click is the user's. After `outputLost()` nothing
  resumes. Pauses up to 1.6 s after leaving are replayed at once; later ones (still within 3 s)
  wait 250 ms so an interruption can be reported first; an interruption within 1 s of an
  automatic replay pauses again.
- **Self-heal + stall watchdog:** while a background cycle is active, every 250 ms: if the video
  claims paused (not user-paused) → `play()`; if `paused === false` but `currentTime` has not
  advanced for 900 ms → `pause()+play()` kick for up to 8 s, then pause so Now Playing matches.
- **Handoff hooks:** calls `window.__onlymusicHandoff.onLeaveForeground/onEnterForeground` when the
  helper exists, and stands down while `window.__onlymusicHandoff.active()` returns true (reserved
  for the Phase 5 native owner).
- **Interactions:** `pointerdown`/`touchstart`/`mousedown`/`keydown` update `lastInteractionAt`,
  used to classify pre-leave pauses as user-initiated.
- **Media element:** `document.querySelector('video.html5-main-video') || ('video')`.

### 2.2 Public API (native → page)

| Function | Purpose |
| --- | --- |
| `leaveForeground()` | Called by `BackgroundPlaybackKeeper` on `willResignActive`; snapshots whether playback was running, cancels any explicit user-paused state from the previous cycle, starts the transition window/self-heal. Returns whether it was playing. |
| `enterForeground()` | Ends the background cycle; a pause landing just before this (system/Now Playing tap as the app activates) is undone if playback was running in background; user pauses are respected. |
| `resume()` | Native resume attempt while backgrounded/transitioning. Returns true if it issued/made a play. Skips when user-paused, handoff active, or window expired. |
| `isPlaying()` | Whether the player was/was not playing for interruption bookkeeping. |
| `resumeAfterInterruption()` | Called on `AVAudioSession` interruption `.ended` with `.shouldResume`. Does nothing if the user paused meanwhile. |
| `setInterruptionActive(active)` | Interruption began/ended. On begin, returns whether to resume later (playing, or paused under 2 s ago by something other than the user). |
| `outputLost()` | Headphones / Bluetooth / car removed: pause and stay paused. |
| `remoteSkip()` | Lock-screen next/previous: clears earlier pause marks. |
| `hasTrack()` / `shouldBePlaying()` | Used to install lock-screen controls and by the between-tracks guard. |
| `remotePause()` / `remotePlay()` / `remoteToggle()` | Explicit user intent from lock-screen/Control Center; `remotePause` marks user-paused so the pause net, self-heal and stall watchdog leave it alone. |
| `remoteSeek(t)` | Seek from the lock screen (`__onlymusic.seek`, else `currentTime`). |

### 2.3 Failure modes

- The page uses a new media element not caught by the selector → update `currentVideo()`.
- A transition longer than 3 s, or a pause event caused by a control the script cannot see, is
  treated as user pause; tune `TRANSITION_WINDOW_MS` only with device log evidence.

---

## 3. `music.js` v0.6.1

- **Injection:** document start, top frame only. Only acts on `music.youtube.com`; elsewhere it
  only announces itself.
- **Global:** `window.__onlymusic = { version, hasPlayerApi, getState, play, pause, seek, next,
  previous, remoteNext, remotePrevious, currentTime, nowPlaying, loadedTrack, restore, streamProbe }`,
  plus the hand-over calls in §3.5.

### 3.1 Player transport

- **`playerApi()` resolution:** `document.querySelector('ytmusic-player').playerApi` if it has
  `getPlayerState`; fallback `#movie_player` if it has `getPlayerState`/`getCurrentTime`.
  Rationale: YTM is rolling out “Wiz” miniplayer components that replace the Polymer
  `ytmusic-player-bar`; the player object is the stable contract. DOM selectors are fallback only.
- **`getState()`** → `{ videoId, title, artist, currentTime, duration, playing, rate, hasPlayerApi }`.
  Fields come from `getVideoData()` (`video_id`/`videoId`, `title`, `author`), `getCurrentTime()`,
  `getDuration()`, `getPlayerState() === 1`; missing fields fall back to the `<video>` element.
- **`play()` / `pause()`:** `playerApi.playVideo()`/`pauseVideo()` (or `play`/`pause`), else the
  `<video>` element. Play promise rejection is swallowed.
- **`seek(t)`:** `playerApi.seekTo(t, true)`, else `video.currentTime = t`.
- **`next()` / `previous()`:** `playerApi.nextVideo()`/`next()`/`seekToNext()` (respectively
  `previousVideo`/`previous`/`seekToPrevious`); if the API call is unavailable, click the first
  existing selector in `NEXT_SELECTORS` / `PREVIOUS_SELECTORS`:
  - next: `ytmusic-player-bar .next-button`, `ytmusic-player-controls .next-button`,
    `tp-yt-paper-icon-button.next-button`, `button.next-button`, `[aria-label="Next song"]`,
    `[aria-label="Next track"]`, `[title="Next song"]`, `[title="Next track"]`.
  - previous: same with `.previous-button`, `[aria-label="Previous song"]`,
    `[aria-label="Previous track"]`, `[title=…]`.
- **`remoteNext()` / `remotePrevious()`:** used by `WebFallbackRemoteControl`; call
  `__onlymusicBg.remoteSkip()`, then `next()` / `previous()`, log `remote next` / `remote previous`, return a boolean handled flag.
- **`nowPlaying()`:** JSON for the lock screen (`WebNowPlaying` in Swift): track, artwork, clock, and
  whether it is playing, buffering, ended, at the end of the queue, or meant to be playing.
- **`loadedTrack()`:** JSON `{ page, title, artist }`, where `page` is `streamProbe()`'s answer.
- **`restore(videoId, time, playing)`:** after a reload, goes back to the saved position. Used by
  `PageRecovery`, which repeats it until it returns true.

### 3.2 Idle / “Are you there?” handling

- Sweeps `ytmusic-you-there-renderer`, `ytmusic-confirm-dialog-renderer`,
  `yt-confirm-dialog-renderer`, `ytd-confirm-dialog-renderer` (MutationObserver throttled 250 ms,
  SPA events, plus a 1.5 s interval).
- Only idle prompts are answered: `ytmusic-you-there-renderer`, or a dialog whose text matches
  `still (watching|listening|there|here)|are you (still )?there|(video|music) paused`.
- Clicks a button whose text **or** `aria-label` (tested separately) matches
  `yes|i'm still here|still listening|continue|continue listening|keep listening` (`ok`/`play`
  only inside `ytmusic-you-there-renderer`), and logs `auto-continued "<label>" prompt`. Each
  dialog is clicked at most once per 1.5 s. Anything else is left alone.
- `window._lact = Date.now()` immediately and every 60 s to keep the session activity timestamp
  fresh (same technique NouTube uses).

### 3.3 Diagnostics state reporter

- Every 1 s (plus one forced report at 2 s after load), `reportState` computes
  `videoId|playing|title`; on change (and as
  `progress` every 5 s while playing, for page recovery) it posts
  `{ type:'player', event:'videoChanged'|'playing'|'paused'|'progress', playing, videoId, title, artist, currentTime,
  duration, rate }`. `videoChanged` also posts a debug `music: track: "<title>" / <artist> api=0|1`.
- Native `DiagnosticsStore` only logs `player` events at os_log debug level (not the ring buffer),
  so the reporter is cheap.

### 3.4 `streamProbe()` (diagnostics only)

- Returns JSON about the audio streams in the page's own player response: `{ videoId, matches,
  trackType, audioFormats, direct, ciphered, hls, sabr, ads }`, or `''` without a player.
- `direct` / `ciphered` are itags with a plain link or one needing a signature. `matches` is false
  while the response still describes another track.
- Makes no request and never returns an address. Used by the diagnostics sheet's "Test current
  track" ([NATIVE_AUDIO.md](NATIVE_AUDIO.md) §5.1).

### 3.5 Hand-over to the native player

Used by `NativePlayback` (NATIVE_AUDIO §5.3). `window.__onlymusicHandoff` (`active()`, `isPlaying()`)
makes `background.js` stand down while native has the sound.

| Call | Effect |
| --- | --- |
| `yieldToNative(videoId)` | Pauses the page; returns JSON `{ time, artwork }`, `'wait'` while the page is loading, or `''` (other track, ad, already native) |
| `resumeFromNative(videoId, time, playing)` | Ends native mode; seeks unless `time` is null, then plays or stays paused. Another track is left alone |
| `takeSong(key, videoId, time, playing)` | As `resumeFromNative`, also for a song the page doesn't have loaded: plays its row, waits for it (15 s at most), then seeks |
| `holdForNative()` | Native goes on although the page had the sound; answers the page's song |
| `skipFromNative(forward)` | Ends native mode and goes to the next or previous track |
| `updateNative(playing, time)` | Native's state, once a second on screen and on every change. True if the page's player bar shows it |

While native is active, the page's media-button handlers (`navigator.mediaSession`) are replaced by
ones that post `nativeCommand`, and restored after. If the page starts playing, it posts
`pagePlaying`; where it handed over (its own play button) it first pauses itself again, and native gets
the press. WebKit can ignore that pause, so it is repeated until the page stays paused; after 2 s
without success `pagePlaying` is posted with `untouched: false` and the page gets the sound back.

**Player bar.** The page is paused, so its own bar would show a play button and an old position. For
`ytmusic-player-controls` (full player) and every `ytmusic-player-bar` (the mini player, and a hidden
one inside the full player), `updateNative`
dispatches `SET_IS_PLAYING` and calls the component's `onVideoProgress(time)`, which leaves the slider
alone during a drag. `playVideo`, `pauseVideo` and `seekTo` on the player object those components use
are replaced by ones that post `nativeCommand` with `bar: true`; for another track, and for our own
calls, they reach the page. The originals are restored before the page gets the sound back. Found on
the live mobile site on 2026-12-27; diagnostics shows "Player bar: not connected" if this changes.

**Muting.** While native is active the page's media element is muted, because WebKit doesn't offer
muted media to Now Playing. Its earlier state is restored on every way back. It is muted only once
native has played for 0.8 s: iOS chooses the next lock-screen entry when WebKit's ends and doesn't look
again, so muting at the hand-over left the lock screen empty.

### 3.6 Failure modes

- playerApi temporarily absent → transport returns false / falls back to `<video>`; `hasPlayerApi()`
  reports false in diagnostics.
- Wiz redesign changing `ytmusic-player` → update `playerApi()` resolution; selectors are only a
  last resort.
- An unexpected dialog without affirmative label → left on screen; check with Web Inspector and add
  the exact label to `AFFIRMATIVE_RE`.

---

## 4. `ui-cleanup.js` v0.1.0

- **Injection:** document end, all frames. Only acts on `music.youtube.com`.
- **Global:** `window.__onlymusicCleanup = { version }`.

### 4.1 CSS hiding (style id `onlymusic-cleanup-style`)

`HIDE_SELECTORS` (hide rules only; unknown selectors are harmless):

- Promo/upsell renderers: `ytmusic-background-promo-renderer`, `ytmusic-mealbar-promo-renderer`,
  `ytmusic-guide-signin-promo-renderer`, `ytmusic-banner-promo-renderer`,
  `ytmusic-promo-shelf-renderer`, `ytmusic-statement-banner-renderer`.
- App hand-off banners: `ytmusic-smart-app-banner`, `ytmusic-smart-app-banner-renderer`,
  `ytmusic-app-install-banner`, `ytmusic-app-promo-renderer`.
- Leftover ad containers: `ytmusic-ad-slot-renderer`, `ytmusic-display-ad-renderer`,
  `ytmusic-promoted-video-renderer`, `ytmusic-companion-slot-renderer`.
- `[data-onlymusic-hidden="1"]` for text-matched nodes.

Also `html { color-scheme: dark !important; }` and sets `<html dark>` when missing.

### 4.2 Label-based hiding

Scans `a, button, tp-yt-paper-button, yt-button-shape button, ytmusic-guide-entry-renderer,
ytmusic-button-renderer` (up to 400 nodes per sweep) and marks `data-onlymusic-hidden="1"` when the
whole normalized `textContent` (≤ 80 chars) or `aria-label` matches:

- `OPEN_APP_RE`: `open in [the] [app|youtube music[ app]]`, `open [the] app`,
  `get [the] [app|youtube music app]`, `get youtube music`, `install [the] app` (case-insensitive,
  whole label).
- `UPSELL_RE`: `get|try|upgrade to|join [youtube] music premium` (whole label).

Whole-label matching avoids hiding normal cards; never matches containers with long text.
Sweeps are debounced (250 ms) with at least 800 ms between runs; triggered by `DOMContentLoaded`,
`yt-navigate-finish`, `yt-page-data-updated`, `ytmusic-app-layout-ready`, and a MutationObserver
(childList subtree + `dark` attribute).

### 4.3 Failure modes

- YTM renames its promo elements → add the new tag to `HIDE_SELECTORS`; text-based hiding still
  catches app-handoff CTAs unless their wording changes (update `OPEN_APP_RE`).
- Avoid adding generic selectors (e.g. `tp-yt-paper-dialog`) to CSS: that would hide sign-in/consent
  dialogs too.

---

## 5. `player.js` v0.4.0

- **Injection:** document start, top frame only. Only acts on `music.youtube.com`.
- **Global:** `window.__onlymusicPlayer`. Swift side: `Onlymusic/Player/PlayerModel.swift`.
- **Purpose:** gives the native player the page's queue, settings, menus, lyrics and comments, and
  presses the page's controls for it. It reads YouTube Music's internals, so every part may be missing:
  without a readable queue the snapshot is `{ ready: false }` and the web player stays.

### 5.1 Snapshot

`snapshot()` is JSON for `PlayerSnapshot`, read from `ytmusic-app.getState()`. It is posted as
`playerSnapshot` 120 ms after the page's store or its layout's player marks change, and only if it differs
from the last one.

- **The current song** is the queue row the page has marked `selected`. `selectedItemIndex` isn't enough: for a
  song picked in the page it keeps its old value until the next song, so it can point past the end of the new
  queue or at another song. Without a mark, the row of the song the player has loaded is used.
- **`loaded`** is the player's song while it has no row (`p0:…`), such as in the half second before a new
  queue arrives. It has no menu.
- **`playerVisible`** is the layout's `player-visible` mark, or a song that is playing, paused or in the page's
  open player: songs picked quickly can lose the mark.

- A song's `key` is its section, place and video ID (`q0:…` queue, `a0:…` songs autoplay adds). It still
  finds the song after the queue has moved.
- `playerOpen` comes from the `player-page-open` attribute. `playerPageUiState` stays
  `FULL_PLAYER_VIEW` when the player is minimised, so it can't be used.
- `bar` is the mini player bar under `ytmusic-app-layout`; the full player holds a second, hidden one.
- Endpoints and tokens never leave the page.

### 5.2 Actions

All answer whether they could be done: `play(key)`, `move(key, to)`, `selectChip(index)`, `saveQueue()`,
`toggleShuffle()`, `cycleRepeat()` (none → all → one), `toggleAutoplay()`, `like(videoId)`, `dislike(videoId)`,
`closePlayer()`, `showNative(on)`, `menu(key)` (JSON rows) and `runMenu(key, id)`.

- **Menu rows:** running a row's endpoint isn't enough (Play next does nothing that way), so
  `runMenu` makes the page's own row off screen and presses it. The row stays 8 s to hear the answer.
- Left out of `menu`: Download, and "Remove from playlist" for YouTube's own mixes.
- **Reordering and removing:** the page doesn't update its current place in the queue, so `move` and
  `runMenu` do. After a removal it could point past the end.
- **`showNative(on)`** hides the page's player and mini bar with CSS. They keep their place.
- With repeat-all and one song in the queue, the page's Next does nothing. That is YouTube Music's rule.

### 5.3 Another song than the page's

Native plays on from its own queue while the page stays paused on an older song.

- **`follow(videoId)`** makes one `next` request for that song: its lyrics and comments tabs and its like button.
  The snapshot's `about` names the song that `like`, `hasLyrics` and `hasComments` are for. `''` or the page's own
  song ends it. The page isn't moved: `SET_INDEX` would make it play.
- **`like(videoId)`, `dislike(videoId)`** refuse any other song than that one. For a followed song the page's own
  button element is made off screen from the song's data and pressed.
- **`takeBack()`**, before the web player goes on, also puts the page's place right after changes to the queue.
- The page's own song can't be removed meanwhile: the page would play the one after it.

### 5.4 Going back

The page adds `/watch` to the history when its player opens, and the page under it again when it closes.
Going back then opened the player, and closing it added the page once more, so there was no way past it.
`player.js` wraps `history.pushState`: while the page's player is open it takes the place of the page under
it, which gets its address and state back when the player closes. Only while the page can be read; with the
web player the history stays the page's own.

### 5.5 Lyrics and comments

`lyrics()` and `comments()` answer a promise of JSON, or `''`. One request per song each; a failure isn't
kept. The comments answer has the count.
The page's links to both follow the song about 0.7 s late, so they wait until the comments token holds the
current song's ID (5 s at most). No source for a song's like count was found.

---

## 6. Bridge summary

See [ARCHITECTURE.md](ARCHITECTURE.md) §5 for the full table. New modules must:

1. Add a `Module` entry to `ScriptLoader.modules` with the right injection time/frame scope.
2. Add its expected name to diagnostics automatically (derived from `ScriptLoader.modules`).
3. Use only `window.webkit.messageHandlers.onlymusic.postMessage({...})` for page → native and a
   namespaced `window.__onlymusic*` global for native → page.
