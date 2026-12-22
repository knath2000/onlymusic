# Setup: build and install on the iPhone

Onlymusic is installed directly on one iPhone with a free Apple Personal Team. No App Store,
TestFlight, or paid account is involved.

## Machine and device facts (recorded 2026-12-22)

| Item | Value |
| --- | --- |
| Mac | macOS 27.4, Xcode 27.3, Swift 6.4.4 |
| iPhone | “Kayla’s iPhone” — iPhone 14 Pro, UDID `00008120-000A75340AC0201E`, iOS 27.4, paired and available |
| Signing team | `ZF7B8XHJ8P` — “Kayla Nath (Personal Team)”, free provisioning |
| Bundle identifier | `com.knath88.onlymusic` |
| Scheme / project | `Onlymusic` / `Onlymusic.xcodeproj` (shared scheme committed) |
| Minimum iOS | 17.0 |
| First installed on device | 2026-12-22 (v0.1.0 build 1, `iOS Team Provisioning Profile: com.knath88.onlymusic`) |

If any of these change (new device, different Apple ID, etc.), update
`Onlymusic.xcodeproj/project.pbxproj` (`DEVELOPMENT_TEAM`, `PRODUCT_BUNDLE_IDENTIFIER`),
`scripts/run-device.sh` (`DEVICE_ID`, `BUNDLE_ID`), and this table.

**Free-team app limit.** `com.knath88.onlymusic` is a different bundle identifier from Onlyu, so
iOS counts it as another sideloaded free-team app. A free team allows 3 active apps per device;
installing a fourth removes the oldest. If Onlymusic is installed as a fourth free-team app, onlyu
may be removed — re-run `../onlyu/scripts/run-device.sh` to bring it back, or plan which two/three
you want active.

## Prerequisites on the iPhone

1. **Developer Mode**: Settings → Privacy & Security → Developer Mode → on (restart required).
   Already enabled for Onlyu; no change needed.
2. **Trust this computer** when prompted.
3. The Apple ID (`knath88@icloud.com`) is signed in to Xcode → Settings → Accounts with the
   personal team.
4. Internet access on the Mac the first time a signing profile is created.

No special entitlements are needed: background audio is the `UIBackgroundModes: audio` Info.plist
key (free teams support it); no App Groups, push, or iCloud.

## Build and run

### From Xcode

```bash
open Onlymusic.xcodeproj
```

Select scheme **Onlymusic** and destination **Kayla’s iPhone**, then Run (⌘R).

### From the command line

```bash
# 1. Compile check only (no signing, no device needed)
scripts/build.sh

# 2. Syntax-check scripts + run harnesses (Node 18+; ~15 s)
scripts/test-scripts.sh

# 3. Build (signed with automatic provisioning) + install only; open Onlymusic from the home screen
ONLYMUSIC_LAUNCH=0 scripts/run-device.sh

# 4. Build + install + launch via devicectl
scripts/run-device.sh
```

`devicectl device process launch` starts a Debug build stopped at a debugger entry point
(“waiting for the debugger”), which can leave the app frozen until Xcode attaches. For a plain
on-device check, install with `ONLYMUSIC_LAUNCH=0` and tap the icon. Debug builds make the web
view inspectable, so the page can be inspected (and its `window.__onlymusic*` APIs driven) from
Safari’s Develop menu while the phone is unlocked and on the same network.

`run-device.sh` runs:

```bash
xcodebuild -project Onlymusic.xcodeproj -scheme Onlymusic \
  -destination "platform=iOS,id=00008120-000A75340AC0201E" \
  -configuration Debug -derivedDataPath build \
  -allowProvisioningUpdates build

xcrun devicectl device install app --device 00008120-000A75340AC0201E \
  build/Build/Products/Debug-iphoneos/Onlymusic.app

xcrun devicectl device process launch --device 00008120-000A75340AC0201E com.knath88.onlymusic
```

Environment overrides: `ONLYMUSIC_DEVICE_ID`, `ONLYMUSIC_BUNDLE_ID`,
`ONLYMUSIC_CONFIGURATION=Release`, `ONLYMUSIC_LAUNCH=0`.

Output: `build/Build/Products/<Configuration>-iphoneos/Onlymusic.app` (`build/` is the derived-data
path and is git-ignored).

## Free Personal Team: what to expect

- **7-day expiry.** Apps signed with a free team stop launching after 7 days. Re-run
  `scripts/run-device.sh` (or ⌘R) to re-sign for another week; app data (login, cookies) survives.
- **3 active apps per device.** See the note above about Onlyu.
- **No App Store Connect / TestFlight / push.** Not needed.
- **Wireless debugging** (Xcode → Window → Devices and Simulators → Connect via network) lets you
  re-sign without a cable as long as the iPhone is unlocked on the same Wi-Fi.
- If weekly re-signing gets annoying later: a paid developer account or an on-device re-signer
  (SideStore/AltStore). Neither is wired up now.

## First-install checklist

1. Device unlocked and on the same Wi-Fi (or USB connected).
2. Run `ONLYMUSIC_LAUNCH=0 scripts/run-device.sh`. Expect `** BUILD SUCCEEDED **`, then devicectl
   install output.
3. If the app does not open: Settings → General → VPN & Device Management → Developer App → trust
   the developer certificate.
4. If install fails with a signature/provisioning error: confirm the Apple ID is still signed in
   to Xcode and the device is online; re-run. `-allowProvisioningUpdates` refreshes the profile.
5. First launch should load `music.youtube.com` in dark mode. If the screen stays black with no
   network activity: check Console output for a missing script resource or content-rule compile
   error, and run `scripts/build.sh`; the bundle should contain `adblock.js`, `background.js`,
   `music.js`, `ui-cleanup.js`, and `adblock-rules.json`.
6. If the app launches to a frozen “waiting for debugger” state, kill it and open it from the home
   screen (or use `ONLYMUSIC_LAUNCH=0`).

## Hidden diagnostics sheet

Three-finger double tap anywhere on the page. It shows:

- App version, content-rule state (`active (8 rules)` or `not loaded`), page-load count, session
  start time.
- Scripts: `adblock`, `background`, `music`, `ui-cleanup` with their reported version and install
  count (green) or `not installed` (red).
- Script stats once adblock reports: `pruned`, `blocked`, `dismissed`, `ssai`.
- Current URL, last `navigation` bridge event.
- Recent logs (last 60 of a 120-entry ring buffer).
- **Copy diagnostics** — plain-text snapshot; **Reload** — reloads YouTube Music.

Use it first to confirm injection before reaching for Web Inspector.

## Debugging with Web Inspector

1. On the iPhone: Settings → Safari → Advanced → **Web Inspector** → on.
2. Connect the iPhone to the Mac (USB or same Wi-Fi with wireless debugging).
3. Open Onlymusic and navigate to the screen you want to inspect.
4. On the Mac in Safari: Develop → **Kayla’s iPhone** → **Onlymusic** → the page. (Enable the
   Develop menu in Safari Settings → Advanced if needed.)
5. In the Console try:
   - `window.__onlymusic.getState()`, `window.__onlymusic.hasPlayerApi()`
   - `window.__onlymusicBg.isPlaying()`, `window.__onlymusic.leaveForeground()`
   - `window.__onlymusicAds` (counters / `ssai`)
   - inspect `ytmusic-player.playerApi.getPlayerResponse()` (check whether `adPlacements` /
     `playerAds` survive, whether `streamingData.adaptiveFormats` has audio formats, direct URLs or
     only `serverAbrStreamingUrl`)
   - `document.querySelector('ytmusic-player-bar')` vs `ytmusic-player` / `#movie_player` after a
     YTM redesign.

To capture a player response on a free account, play a track and watch Network (filter `player`)
with the inspector open; look for `adPlacements`, `playerAds`, `adSlots`, and YTM promo renderers
in `browse`/`next` responses.

### Native logs

`os_log` from `Support/Log.swift` (subsystem `com.knath88.onlymusic`) appears in **Console.app**
with the iPhone selected (filter process `Onlymusic`), or collect from the Mac:

```bash
sudo /usr/bin/log collect --device-udid 00008120-000A75340AC0201E --last 5m --output onlymusic.logarchive
/usr/bin/log show onlymusic.logarchive --predicate 'process == "Onlymusic"' --info --debug --style compact
```

To see stdout/stderr while attached:

```bash
xcrun devicectl device process launch --device 00008120-000A75340AC0201E --console --terminate-existing com.knath88.onlymusic
```

Log lines to look for while testing background playback:

- `willResignActive: session=category=Playback/MoviePlayback options=exclusive live=exclusive activated=1 leaveForeground -> true`
- `didEnterBackground: session=… options=exclusive live=exclusive … task=true`
- `remote-control: installed (web fallback) exclusive=1 … live=exclusive`
- `now playing: published title="…" artist="…" state=playing`
- `remote-control: pause received (web fallback)` / `-> handled`
- `didBecomeActive (enterForeground, playing=true, session=… live=exclusive …)`
- No `audio interruption began` or `exclusive session re-asserted` lines at lock/unlock: the session
  must stay stable across the transition.

## Editing the project

- The Xcode target uses a **file-system-synchronized group** (`Onlymusic/`): any `.swift`, `.js`,
  `.json`, or `.xcassets` added under `Onlymusic/` is included automatically. No `project.pbxproj`
  edits are needed for new source or resource files.
- New script modules must also be registered in `ScriptLoader.modules` (order matters; see
  [ARCHITECTURE.md](ARCHITECTURE.md) §4).
- After editing a script, run `scripts/test-scripts.sh` (Node 18+).
- `Config/Info.plist` is a partial plist merged with generated keys
  (`GENERATE_INFOPLIST_FILE = YES`): only non-generated keys (`UIBackgroundModes`,
  `ITSAppUsesNonExemptEncryption`).
- The display name and orientations live in target build settings (`INFOPLIST_KEY_*`).

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| “Untrusted Developer” alert | Certificate not trusted | Settings → General → VPN & Device Management → trust developer |
| App stops launching after ~7 days | Free provisioning expired | Re-run `scripts/run-device.sh` |
| Install removed onlyu | 3-app free-team limit | Re-run `../onlyu/scripts/run-device.sh` or accept the newer app set |
| Build fails: no signing certificate / team | Apple ID signed out of Xcode | Xcode → Settings → Accounts → sign in |
| `devicectl` cannot find device | iPhone locked/asleep/Wi-Fi dropped | Unlock, reconnect USB, `xcrun devicectl list devices` |
| Black screen on launch | Script resource missing or rule JSON invalid | Check logs for `[Onlymusic]`; `plutil -lint Config/Info.plist`; re-run `scripts/build.sh` |
| Web Inspector shows no Onlymusic page | Web Inspector off, or Release build not inspectable | Enable Web Inspector; use Debug configuration |
| Google says “This browser or app may not be secure” | Web-view sign-in refused | Retry; confirm no custom user agent is set; try another network |
| Lock screen has no controls / pause does nothing | Session category not non-mixable or WebFallbackRemoteControl not installed | Check logs for `remote-control: installed (web fallback) exclusive=1` and `live=exclusive`; report in TESTING §2 |
| Audible ~1 s gap right after locking, though `paused=false` | Audio session category/activation changed while WebKit was playing (interrupts the audio pipeline) | Do not call `setCategory`/`setActive`/`deactivate` in lock/unlock transitions; check for `audio interruption began` during the transition |
| Ads audible | Free-account ad keys changed / SSAI | Capture the player response keys with Web Inspector and update `adblock.js` tables; check `ssai` stat |
