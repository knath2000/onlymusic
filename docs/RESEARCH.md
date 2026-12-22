# Research: YouTube Music as a web-app wrapper (2026-12-22)

This investigation asked: can Onlyu’s approach (wrap the site’s mobile web client in a `WKWebView`
with injected scripts) work for **YouTube Music**, and what changes for music? Findings below are
from the live mobile web build, open-source prior art and Onlyu’s device-proven audio stack.

## 1. What `music.youtube.com` serves to an iPhone

Fetched `https://music.youtube.com/` with an iPhone Safari user agent (2026-12-22):

- HTTP 200 HTML that boots the `ytmusicweb` bundle (`ytmusicweb.yt_music_web…`, 5.2 MB main JS).
- InnerTube configuration: `INNERTUBE_CLIENT_NAME = WEB_REMIX` (client id **67**),
  `INNERTUBE_CLIENT_VERSION = 1.20261213.16.00`, player script
  `/s/player/e03ac44d/player_es6.vflset/en_US/base.js`.
- `EXPERIMENT_FLAGS` include `enable_in_app_backgrounding_mobile_web`, `enable_mini_app_web_ads`,
  `enable_mini_app_web_ads_player`, `enable_pause_ads_on_ytv_html5`, `music_web_enable_ad_pause_fix`,
  `music_web_ping_ad_start`, `web_propagate_visibility_to_application_state`, and
  `enable_music_mweb_player_page_modernization` / `enable_new_music_mweb_player_bar`.
- The translation bundle contains `YOUTUBE_MUSIC_PREMIUM_REQUIRED`, `SPONSORED_AD_BADGE`, and
  background-playback gates — free accounts are ad-supported and background play is gated by the
  page.
- The bundle registers `ytmusic-you-there-renderer` (the “Are you there?” dialog), preloads the
  standard YouTube HTML5 player (`ytmusic-player` → `playerApi`, underlying `<video>`), and contains
  promo custom elements such as `ytmusic-background-promo-renderer`,
  `ytmusic-guide-signin-promo-renderer`, `ytmusic-mealbar-promo-renderer`.

A signed-out `/youtubei/v1/player` request with `WEB_REMIX` context and a track id returns
`playabilityStatus: "The page needs to be reloaded."` without a full browser session/cookies (and
no streaming data in that bare request); the web player itself has the session and tokens. This is
why v0.1 leaves streaming to the page and Phase 5 reads candidates from the page/response first.

**Implication:** YouTube Music is an ordinary account-backed mobile web app. It can be wrapped
exactly like Onlyu; the differences are UI/audio and idle-prompt behaviour, not a new protocol.

## 2. Prior art (existence proofs)

| Project | Platform | Approach / relevance |
| --- | --- | --- |
| [NouTube](https://github.com/nonbili/NouTube) | Android, iOS (TestFlight), desktop, extension | Wraps `m.youtube.com` **and** `music.youtube.com`; injects code to block ads by rewriting `/youtubei/v1/*` responses and hooks playback controls for background play. Its content script also refreshes `window._lact` every minute so long background playback does not hit the idle prompt. Strongest evidence the wrapper model works for music. |
| [Musix](https://github.com/amvprosox/musix) (write-up at [amvprosox.com](https://amvprosox.com/case-studies/musix)) | iOS (SwiftUI + `WKWebView`), Android, desktop | iOS app using a `WKWebView` engine for the official YouTube Music web player, background audio, persistent mini player, CarPlay/Siri, ad block pipeline. Notes a fixed bug where songs stopped a few seconds after play due to stale audio interruptions — our `BackgroundPlaybackKeeper` interruption handling is the same class of problem. |
| [Kaset](https://github.com/sozercan/kaset) | macOS WebKit + AVFoundation | Uses YouTube Music in WebKit and adds **native AVFoundation playback** for eligible tracks. Its [playback docs](https://github.com/sozercan/kaset/blob/main/docs/playback.md) document the YTM player API (`ytmusic-player.playerApi`, `getVideoId`, `<video>` progress), ad detection via `getPresentingPlayerType() === 2` / `ad-showing`, and queue/Up-Next injection. Its [ADR-0058](https://github.com/sozercan/kaset/blob/main/docs/adr/0058-experimental-native-audio.md) is the basis for [NATIVE_AUDIO.md](NATIVE_AUDIO.md). |
| Open-source userscripts | Browser | The GreasyFork “[TEST] YouTube Music iOS Background Playback” and rxliuli’s `youtube-music-background-play` override visibility/`hasFocus` and block `visibilitychange`/`pagehide`/`blur`; rxliuli’s script also auto-clicks the Yes button on `ytmusic-you-there-renderer` and uses a middleware (Vista) to intercept events on `window`/`document`. Those scripts alone are not reliable for iPhone lock (one README says the mweb background flag fails on locked iPhones in Safari); Onlyu’s native audio-session/background-task/pause-net stack is what made lock playback work in an app. |
| uBlock Origin filters / userscripts | Browser | Filter lists target **`music.youtube.com`** explicitly with the same player ad fields (`adPlacements`, `playerAds`, `adSlots`) and `JSON.parse`/fetch/XHR hooks. | 

## 3. Ad blocking on YouTube Music

- Player ads are scheduled from the `/youtubei/v1/player` response. Current open-source blockers
  (uBO filter list, “YouTube DeAd — YouTube & YT Music API-Level Ad Blocker”, vBlockTube, Onlyu’s
  `adblock.js`) prune `adPlacements`, `playerAds`, `adSlots`, `adBreakHeartbeatParams`, and
  `auxiliaryUi.messageRenderers.upsellDialogRenderer`; uBO includes `music.youtube.com` in the same
  rules as YouTube. Onlyu’s `adblock.js` already matches host `*.youtube.com` and endpoints
  `/youtubei/v1/(player|next|browse|search|reel|guide)`.
- YouTube Music also has **premium/upsell and app-install surfaces** (promo renderers, guide sign-in
  promo, mealbar, “Open in app” CTA). These are separate from video ads; `ui-cleanup.js` hides the
  known promo custom elements and whole-label CTAs.
- Video-era problems carry over in part: **SABR** (serverAbrStreamingUrl, UMP) can remove direct
  stream URLs; **SSAI/SSAP** ads are stitched server-side and cannot be pruned from JSON (Onlyu
  records `serverStitchedAd` in `ssai`); enforcement dialogs (`Ad blockers violate…`,
  `Experiencing interruptions?`) and idle prompts exist and need dismissal. Onlyu’s `adblock.js`
  v0.2.0 (Dec 2026) already handles these for `m.youtube.com`; v0.3.0 adds YTM keys and selectors.
- Free-account responses can include ads; Kaset’s ADR notes that once an account’s player response
  shows ads it skips native resolution for that session. For Onlymusic, native candidates from an
  ad-bearing response are disallowed (stay on web, which is pruned).
- Open-source YTM “premium hack” userscripts exist (modify `serializedExperimentFlags`), but that is
  fragile and account-risky; Onlymusic keeps the response-pruning approach.

## 4. Background playback findings inherited from Onlyu

These are device findings from Onlyu on the same iPhone/iOS (its architecture doc is the source):

- An active non-mixed main-process `AVAudioSession` interrupts WebKit's foreground audio → activate
  the session only on leaving the foreground.
- `.mixWithOthers` avoids interrupting WebKit but the mixable session gets **no lock-screen remote
  commands** → upgrade to non-mixable exclusive (`activateExclusive()`) when the web fallback owns
  the lock screen, and re-assert every 500 ms because WebKit can reset the shared session.
- Locking produces multiple WebKit pauses up to ~1.5 s after `willResignActive` → a 3 s transition
  window and 20 × 150 ms native resume attempts; pauses after the window (beyond transition) are
  respected as user pauses.
- The background task must be held ~28 s (not 1 s) so WebKit can establish background audio before
  suspension.
- Ghost playing (`paused=false`, frozen `currentTime`) needs a stall watchdog with `pause()+play()`
  kicks, then pause if unrecoverable.
- `UIBackgroundModes: audio` + default Safari UA + `.default()` data store are sufficient for
  Google sign-in and background audio.

These were ported into Onlymusic; **they still need re-verification for YTM** on device (TESTING §2).

### Superseded: the lock-time session upgrade caused an audible ~1 s gap (2026-12-22)

Device logs and user feedback on Onlymusic v0.1 (background v0.5.2) showed locking while a song was
playing produced a ~1 s audible pause even though WebKit's `<video>` resumed within ~14 ms
(`paused=false`, `currentTime` advancing). The JS pause-net/self-heal/resume loops looked healthy
because they only inspect the media element, not audible output.

**Root cause — audio-session churn while WebKit was actively playing.** In one lock transition:

1. `willResignActive` activated the mixable session;
2. `WebFallbackRemoteControl.install()` immediately switched the active session to non-mixable
   exclusive;
3. `didEnterBackground` called `activate()` again → `setActive` failed → the old fallback silently
   re-applied the mixable category (and cleared the error, logging `audioSession=failed(unknown)`);
4. the 500 ms refresh tick re-asserted exclusive.

So the app flipped mixable → exclusive → mixable → exclusive in under a second, and an
`AVAudioSession` interruption landed mid-transition (`audio interruption began (reason=0 …
otherAudio=true)`). The pipeline was interrupted while the element kept reporting playing, so every
resume path was a no-op and the user heard silence. Unlocking had the mirror problem:
`restoreForeground()` deactivated with `.notifyOthersOnDeactivation` while WebKit was still playing.

**Resolution (verified on device 2026-12-22, user confirmed lock playback is now seamless):**

- Use **one stable category** for the app lifetime: `.playback` / `.moviePlayback` without
  `.mixWithOthers`, configured at launch while inactive. As a music app Onlymusic is always
  eligible to own Now Playing; there is no mixable→exclusive upgrade step. WebKit activates the
  shared session when media starts.
- Never call `setCategory`, `setActive`, or `setActive(false)` during lock/unlock transitions while
  WebKit may be playing. The 500 ms remote tick only restores the category if it actually drifted.
- Deactivate only when returning to the foreground **and** nothing is playing (`deactivateIfIdle`).
- Gate all page-side resume paths on a real `AVAudioSession` interruption (`setInterruptionActive`);
  resume after `.ended` with `.shouldResume` re-activates the same session (no category change).
- Diagnostics must show a stable `category=Playback/MoviePlayback options=exclusive live=exclusive`
  and no `audio interruption began` across lock.

The earlier inherited rule “upgrade to exclusive at lock and re-assert every 500 ms” is superseded:
a mixable session cannot receive remote commands, but switching category on an active WebKit audio
session is worse than simply staying non-mixable from launch. The inherited rule “activate the
session only on leaving the foreground” is also superseded — leave WebKit's already-active session
alone; activating before playback in the foreground caused the earlier watch-video interruption.

## 5. Native audio facts (for Phase 5)

From Kaset’s ADR-0058 and playback docs:

- Guest `WEB_REMIX` requests with an anonymous visitor ID return an AAC stream at ≈128 kbps
  (itag **140**), served both as a fragmented-MP4 **file** and as **HLS segments**. Without a
  visitor id YouTube usually answers with a sign-in challenge.
- Premium accounts get a second AAC stream at ≈256 kbps (itag **141**) only from the signed-in
  Music player request; its URL is protected by a ciphered `signature` and an `n` parameter solved
  by functions in the player script. Kaset uses the yt-dlp/ejs solver (`yt.solver.lib.min.js` +
  core, ~2 s once per player version) inside bridge-less JS contexts.
- AVFoundation doubles the reported length of the plain AAC file and does not end the item when the
  audio ends; Kaset requests the segment index (first ~1 KiB) and builds an HLS playlist of byte
  ranges, or uses the HLS manifest. Some visitor ids get the file refused past the first MiB.
- Kaset’s WebKit path: one persistent WebView keeps the YTM app shell alive; progress/duration come
  from the `<video>` element bound to the media identity; ad detection uses
  `getPresentingPlayerType(true) === 2` on the movie player/music `playerApi`, with `ad-showing` /
  `ad-interrupting` as fallbacks; native play reports update YTM history.
- Musix’s iOS write-up notes songs stopping a few seconds after play due to stale audio
  interruptions — native players must ignore stale interruption events after a session hand-off.

This supports a staged native design: first a low-risk handoff using page-resolved candidates, then
a native-primary `AVQueuePlayer` with gapless/crossfade. See [NATIVE_AUDIO.md](NATIVE_AUDIO.md).

## 6. Open questions for device testing

1. Does YouTube Music’s locked background playback survive auto-advance with the ported
   `background.js` + `WebFallbackRemoteControl` unchanged? (`music.js` `_lact` heartbeat and
   “Are you there?” auto-continue are the YTM-specific additions.)
2. Which exact ad keys/renderers does a free account’s YTM player response use in the current
   build? (Capture with Web Inspector; update `adblock.js` tables if new keys appear.)
3. Does `playerApi.getPlayerResponse()` expose direct AAC audio formats for the playing track on a
   free account, or only SABR/UMP? (Gates Stage A handoff.)
4. What do YTM’s lock-screen `document.title`/`mediaSession.metadata` look like vs.
   `playerApi.getVideoData()`? (`WebFallbackRemoteControl.nowPlayingJS` tries API → DOM → title.)
5. With the 2026 “Wiz” miniplayer rollout, does `ytmusic-player.playerApi` remain available in the
   same form? (All transport/metadata queries depend on it first.)

## Sources

- Live `music.youtube.com` HTML/ytcfg/main JS bundle fetched 2026-12-22 with an iPhone Safari UA
  (client `WEB_REMIX`, version 1.20261213.16.00).
- Onlyu project docs and code in `../onlyu`: `docs/ARCHITECTURE.md` (device findings, background,
  remote control, adblock), `docs/RESEARCH.md`, `Onlyu/Scripts/{adblock,background}.js`.
- NouTube — <https://github.com/nonbili/NouTube> (README; `content/intercept.ts`, `content/main.ts`).
- Musix case study — <https://amvprosox.com/case-studies/musix>.
- Kaset — <https://github.com/sozercan/kaset>: `docs/playback.md`,
  `docs/adr/0058-experimental-native-audio.md`.
- GreasyFork: “[TEST] YouTube Music iOS Background Playback”,
  `https://greasyfork.org/en/scripts/573142-test-youtube-music-ios-background-playback/code`;
  rxliuli `youtube-music-background-play` gist and repo.
- uBlock Origin uAssets `filters/filters.txt` (`music.youtube.com` rules for
  `adPlacements`/`playerAds`/`adSlots`); “YouTube DeAd — YouTube & YT Music API-Level Ad Blocker”
  (GreasyFork 576471); vBlockTube (GreasyFork 557720).
- GuFFy12/YouTube-Music-Hack — <https://github.com/guffy12/youtube-music-hack> (userscript
  experiment-flag approach; background play noted as failing on locked iPhones in Safari).
