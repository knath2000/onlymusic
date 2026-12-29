# Onlymusic

A personal-use iPhone app for listening to **YouTube Music without ads**, with **background playback**, lock-screen play/pause/seek/next/previous, and Google sign-in.

Onlymusic does not rebuild YouTube Music. It wraps YouTube Music's own mobile web app (`music.youtube.com`) in a single `WKWebView` and adds a thin native Swift shell plus four injected scripts. Feeds, search, library, playlists, lyrics, queue, recommendations and sign-in are YouTube Music's own; streaming (SABR, PoToken, signature handling) stays with YouTube Music's own web player whenever native playback can't get a song.

It is a **music-only sibling** of [Onlyu](../onlyu), which wraps `m.youtube.com` for video. The background-playback engine, remote-control ownership and adblock response-pruning layers are forked from Onlyu (same author). The video shell (watch web view, miniplayer, router/lifecycle, PiP/fullscreen, native queue, tab bar) is deliberately not carried over: YouTube Music already has a persistent player bar and queue.

> Personal project. Built and installed on one iPhone with a free Apple Personal Team. Not for App Store distribution. Not affiliated with or endorsed by Google or YouTube.

## Status

| Phase | What | State |
| --- | --- | --- |
| 0 | Project scaffold, donor port, docs | ✅ done (v0.1.0, build 1): unsigned build succeeds, all four script harnesses pass |
| 1 | Device setup, sign-in, diagnostics, YTM page load | ✅ installed on the paired iPhone 2026-12-22 (`com.knath88.onlymusic`); first use confirmed by user: “seems to work great so far” |
| 2 | Background audio + lock-screen remote (play/pause/seek/next/previous, artwork) | 🟡 implemented (forked from Onlyu, YTM metadata + next/prev added); device passes positive, latest on build 6 (2026-12-26); detailed checklist in `docs/TESTING.md` §2 still to be recorded |
| 3 | Ad blocking on a free account (player-response pruning + rules + cleanup) | 🟡 implemented (forked; YTM keys/prompts added); first device pass positive, free-account ad verification in `docs/TESTING.md` §3 still to be recorded |
| 4 | YTM cleanup and polish (promo banners, sleep timer, diagnostics, app icon) | 🟡 cleanup and edge-to-edge neon app icon implemented; sleep timer planned |
| 5 | Native AVPlayer / gapless playback | 🔶 plays every song by default, the web player is the fallback (build 12); iPhone checks open, gaps not measured — see [docs/NATIVE_AUDIO.md](docs/NATIVE_AUDIO.md) |

## How it works

```
                       ┌──────────────── Onlymusic.app ────────────────┐
                       │ SwiftUI: ContentView                          │
                       │  └─ WebViewContainer → BrowserController      │
                       │       ├─ single WKWebView → music.youtube.com │
                       │       ├─ BackgroundPlaybackKeeper             │
                       │       │   └─ PlaybackAudioSession             │
                       │       │   └─ WebFallbackRemoteControl         │
                       │       ├─ ContentRuleStore (WKContentRuleList) │
                       │       ├─ ScriptLoader (WKUserScripts)         │
                       │       └─ DiagnosticsStore                    │
                       └───────────────────────┬───────────────────────┘
                                               │
                     music.youtube.com (WEB_REMIX client) ── mobile web app UI
                       ├─ adblock.js     prunes ad fields from /youtubei/v1/* responses
                       ├─ background.js  visibility spoof + background cycle + pause net
                       ├─ music.js       playerApi transport, "Are you there?", _lact, state
                       └─ ui-cleanup.js  hides promos, "Open in app" links, forces dark
```

Background playback uses the recipe Onlyu proved on device, refined after the 2026-12-22 lock-gap investigation:

1. `UIBackgroundModes: audio` and one stable non-mixable `AVAudioSession` `.playback` category configured at launch while inactive. WebKit activates the shared session when media starts; the app never changes category at lock/unlock.
2. On leaving the foreground: the audio session is left untouched, `background.js` snapshots that playback was running, a background task is held for up to ~28 s, and native calls `resume()` every 150 ms while the page undoes WebKit's transition pauses (skipped during real audio interruptions).
3. Lock screen: `WebFallbackRemoteControl` publishes `MPNowPlayingInfoCenter` metadata/artwork/progress when they change (checked every 1 s while playing) and handles play/pause/toggle/seek/next/previous from `MPRemoteCommandCenter`. It never re-activates or re-categorizes the session while WebKit is playing.
4. On returning to the foreground: remote targets/Now Playing are cleared, but the session is deactivated only if playback is idle.

Since build 12 an `AVQueuePlayer` takes the sound over a few seconds after a song starts and plays on through the queue. The points above are for the web player, which takes over whenever native can't play a song, or always with Player: Web in the diagnostics sheet. See [docs/NATIVE_AUDIO.md](docs/NATIVE_AUDIO.md) §5.3.

## Quickstart

Requirements: macOS with Xcode 27+, the paired iPhone with Developer Mode enabled, and the Apple ID signed in to Xcode (Personal Team `ZF7B8XHJ8P`).

```bash
# compile check, no signing, no device
scripts/build.sh

# syntax-check injected scripts + script harnesses (Node 18+, ~15 s)
scripts/test-scripts.sh

# build + install on the paired iPhone (installs only; open from the home screen)
ONLYMUSIC_LAUNCH=0 scripts/run-device.sh

# build + install + launch via devicectl
scripts/run-device.sh
```

See [docs/SETUP.md](docs/SETUP.md) for signing, the 7-day free-team expiry, the hidden diagnostics sheet and debugging. **Note:** `com.knath88.onlymusic` is a new bundle identifier, so it counts as another free-team app on the device (3 active apps maximum; installing a fourth removes the oldest sideloaded free-team app). Onlyu should stay installed if you want to keep using it.

## Docs

| Doc | What is in it |
| --- | --- |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Current shell, web-view configuration, script order, bridge protocol, background/remote flows, native-audio integration points |
| [docs/NATIVE_AUDIO.md](docs/NATIVE_AUDIO.md) | Design for AVPlayer / gapless / crossfade: options, components, stream facts, milestones, risks |
| [docs/PLAN.md](docs/PLAN.md) | Goal, decisions, phases with acceptance criteria, risks |
| [docs/SETUP.md](docs/SETUP.md) | Xcode signing with the Personal Team, run-device script, diagnostics sheet, Web Inspector, logs |
| [docs/TESTING.md](docs/TESTING.md) | Manual acceptance checklists for sign-in, background play, lock screen, ads, cleanup |
| [docs/USERSCRIPTS.md](docs/USERSCRIPTS.md) | Spec for each injected script: hooks, keys/selectors, public APIs, failure modes |
| [docs/RESEARCH.md](docs/RESEARCH.md) | What was learned about YouTube Music's web app and prior art, with sources |

## Repository layout

```
Onlymusic.xcodeproj/        Xcode project (synchronized-folder project, shared scheme)
Onlymusic/
  App/                      App entry, BrowserModel, ContentView, PlaybackAudioSession,
                            BackgroundPlaybackKeeper, lock-screen controls
  Web/                      WKWebView configuration, ScriptLoader, ContentRuleStore,
                            BrowserController (single web view), PagePlayer, NavigationPolicy
  Playback/                 One track through AVPlayer on request, and its stream test
  Bridge/                   Typed bridge messages + weak script-message handler
  Features/                 DiagnosticsStore + DiagnosticsView
  Support/                  AppInfo, logging, background task and notification helpers
  Scripts/                  Injected user scripts: adblock, background, music, ui-cleanup
  Resources/                WKContentRuleList JSON (adblock-rules.json)
  Assets.xcassets/          App icon (edge-to-edge neon logo, opaque 1024×1024 PNG) / accent colour
Config/Info.plist           Partial plist merged with generated keys (UIBackgroundModes)
scripts/                    build.sh, run-device.sh, test-scripts.sh, tests/*.test.mjs
docs/                       Architecture, native audio, plan, setup, testing, userscripts, research
```

## Ground rules

- **No remote code.** All injected JavaScript ships inside the app bundle.
- **No player without the web player behind it.** Native AVPlayer plays by default, but the web player starts every pick and takes over on any failure.
- **Default Safari-like user agent.** No `applicationNameForUserAgent`: Google refuses sign-in from web views that advertise themselves as embedded apps.
- **Fail soft.** A broken injected script must never stop playback; each module is guarded, versioned and announces itself over the bridge.
- **Personal-use posture.** No YouTube branding or "ad-free" promises in bundle display name or metadata; no App Store distribution.

## Credits / donor map

| From Onlyu | In Onlymusic |
| --- | --- |
| `PlaybackAudioSession`, `BackgroundPlaybackKeeper`, `WebFallbackRemoteControl` | copied and adapted (native-handoff hooks removed; YTM metadata, artwork, next/previous added) |
| `adblock.js`, `adblock-rules.json`, `ContentRuleStore` | copied; YTM promo keys and prompts added |
| `background.js` | copied with namespace rename only |
| `WeakScriptMessageHandler`, `AppInfo`, project layout, build scripts, docs structure | copied/adapted |
| `BrowserController`, `NativeAudioHandoff`, video scripts | **not copied** (single-view YTM shell is new; native path is redesigned in `docs/NATIVE_AUDIO.md`) |
