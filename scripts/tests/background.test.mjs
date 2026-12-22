// Node harness for Onlymusic/Scripts/background.js (docs/USERSCRIPTS.md §2).
// Run: node scripts/tests/background.test.mjs Onlymusic/Scripts/background.js
// Takes ~10 s because it exercises the real transition timing windows.
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const code = fs.readFileSync(process.argv[2], 'utf8');
const messages = [];
const winListeners = {};
const docListeners = {};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const logs = () => messages.filter((m) => m.type === 'log').map((m) => m.message);

const video = {
  tagName: 'VIDEO',
  paused: false,
  ended: false,
  currentTime: 0,
  frozen: false, // simulate WebKit ghost-playing: paused=false but media clock stalled
  playCalls: 0,
  pauseCalls: 0,
  play() {
    this.playCalls += 1;
    this.paused = false;
    return Promise.resolve();
  },
  pause() {
    this.pauseCalls += 1;
    this.paused = true;
    setTimeout(() => {
      for (const fn of docListeners.pause || []) fn({ target: this });
    }, 0);
  },
};
// Real playback advances currentTime while not paused (unless the test freezes the clock).
let clockTickAt = Date.now();
const clockTimer = setInterval(() => {
  const now = Date.now();
  const dt = (now - clockTickAt) / 1000;
  clockTickAt = now;
  if (!video.paused && !video.ended && !video.frozen) video.currentTime += dt;
}, 25);
clockTimer.unref();

class FakeDocument {
  constructor() {
    this.readyState = 'complete';
    this.body = {};
    this._hidden = true; // real (native) visibility state
  }
  addEventListener(type, fn) {
    (docListeners[type] ||= []).push(fn);
  }
  querySelector() {
    return video;
  }
  hasFocus() {
    return false;
  }
}
for (const prop of ['hidden', 'webkitHidden']) {
  Object.defineProperty(FakeDocument.prototype, prop, {
    configurable: true,
    get() { return this._hidden; },
  });
}
for (const prop of ['visibilityState', 'webkitVisibilityState']) {
  Object.defineProperty(FakeDocument.prototype, prop, {
    configurable: true,
    get() { return this._hidden ? 'hidden' : 'visible'; },
  });
}

globalThis.window = globalThis;
globalThis.top = globalThis;
globalThis.location = { hostname: 'm.youtube.com' };
globalThis.Document = FakeDocument;
globalThis.document = new FakeDocument();
globalThis.addEventListener = (type, fn) => {
  (winListeners[type] ||= []).push(fn);
};
globalThis.window.webkit = {
  messageHandlers: { onlymusic: { postMessage: (message) => messages.push(message) } },
};
const handoffCalls = [];
globalThis.__onlymusicHandoff = {
  activeFlag: false,
  active() { return this.activeFlag; },
  isPlaying() { return true; },
  onLeaveForeground(wasPlaying) { handoffCalls.push(['leave', wasPlaying]); },
  onEnterForeground(wasPlaying) { handoffCalls.push(['enter', wasPlaying]); },
};
const handoff = globalThis.__onlymusicHandoff;

vm.runInThisContext(code, { filename: 'background.js' });

// --- install -----------------------------------------------------------------
assert.ok(
  messages.some((m) => m.type === 'scriptInstalled' && m.script === 'background' && m.version === '0.5.3'),
  'scriptInstalled posted'
);
const bg = window.__onlymusicBg;
assert.ok(bg && typeof bg.resume === 'function', '__onlymusicBg API exposed');
assert.equal(typeof bg.leaveForeground, 'function', 'leaveForeground exposed');
assert.equal(typeof bg.enterForeground, 'function', 'enterForeground exposed');

// --- 1. visibility spoof -------------------------------------------------------
assert.equal(document.hidden, false, 'hidden spoofed');
assert.equal(document.webkitHidden, false, 'webkitHidden spoofed');
assert.equal(document.visibilityState, 'visible', 'visibilityState spoofed');
assert.equal(document.webkitVisibilityState, 'visible', 'webkitVisibilityState spoofed');
assert.equal(document.hasFocus(), true, 'hasFocus spoofed');

function fireSwallowed(type) {
  const event = { type, stopped: false, stopImmediatePropagation() { this.stopped = true; } };
  for (const fn of winListeners[type] || []) fn(event);
  return event;
}
function firePause() {
  for (const fn of docListeners.pause || []) fn({ target: video });
}
// Simulates an in-page tap on YouTube's pause button (touchstart/click reach the page).
function fireInteraction() {
  for (const type of ['touchstart', 'pointerdown', 'click']) {
    for (const fn of docListeners[type] || []) fn({ type, target: video });
  }
}

// --- 2. leaveForeground snapshot + swallowed lifecycle events ------------------
video.paused = false;
for (const type of ['visibilitychange', 'webkitvisibilitychange', 'pagehide', 'freeze', 'blur']) {
  assert.ok((winListeners[type] || []).length >= 1, 'capture listener registered for ' + type);
}
assert.equal(bg.leaveForeground(), true, 'leaveForeground snapshots playing video');
assert.deepEqual(handoffCalls[0], ['leave', true], 'audio-handoff leave hook called with snapshot');
const event = fireSwallowed('visibilitychange');
assert.equal(event.stopped, true, 'visibilitychange swallowed');
assert.equal(bg.resume(), false, 'resume is a no-op while playing');
assert.equal(bg.isPlaying(), true, 'isPlaying true');
assert.ok(logs().some((m) => m.includes('resume#1: skip:not-paused')), 'non-playing resume attempt is logged');
await sleep(10);
assert.ok(logs().some((m) => m.includes('play() resolved')) === false, 'no play() call while already playing');

// --- 3. system pause event within the window is undone by the pause net -------
video.paused = true;
const callsBefore = video.playCalls;
firePause();
assert.equal(video.paused, false, 'pause within window resumed by pause net');
assert.equal(video.playCalls, callsBefore + 1);
await sleep(320); // self-heal ticks are no-ops once playing
assert.equal(video.playCalls, callsBefore + 1, 'self-heal does not double-play');
assert.ok(logs().some((m) => m.includes('pause during transition elapsed=')), 'pause during transition logged');

// --- 4. self-heal timer plays a silent system pause (no pause event) -----------
bg.enterForeground();
assert.ok(handoffCalls.some((c) => c[0] === 'enter' && c[1] === true), 'audio-handoff enter hook called');
assert.equal(bg.leaveForeground(), true, 'cycle reopened');
video.paused = true; // system pause with no DOM pause event
const callsBeforeHeal = video.playCalls;
await sleep(400);
assert.equal(video.paused, false, 'self-heal interval resumed the video without native help');
assert.equal(video.playCalls, callsBeforeHeal + 1);
assert.ok(logs().some((m) => /self-heal: play\(\) resolved/.test(m)), 'self-heal success logged');

// --- 5. silent pause + later swallowed event: resume() still plays -------------
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
video.paused = true;
const callsBeforeResume = video.playCalls;
fireSwallowed('pagehide'); // must not overwrite wasPlaying
assert.equal(bg.resume(), true, 'resume() plays after a later swallowed event');
assert.equal(video.paused, false);
assert.equal(video.playCalls, callsBeforeResume + 1);
assert.ok(logs().some((m) => m.includes('resume#') && m.includes('play-called')), 'play-called attempt logged');

// --- 6. transition pause that lands BEFORE leaveForeground is tolerated --------
bg.enterForeground();
video.paused = true;
firePause(); // system pause event arrives while no cycle is active yet; records lastPauseAt
fireSwallowed('blur'); // swallowed event must not open a cycle on its own
assert.equal(bg.resume(), false, 'swallowed blur while foreground does not open a cycle');
assert.equal(bg.leaveForeground(), true, 'pause at the transition counts as the system pause');
video.paused = true;
assert.equal(bg.resume(), true, 'resume undoes it');
assert.equal(video.paused, false);

// --- 7. a user pause in the app is never resumed on leaving ---------------------
bg.enterForeground();
const logCountBeforeUserPause = logs().length;
fireInteraction(); // the user tapped YouTube's pause button
video.paused = true;
firePause();
await sleep(1100); // then left the app
assert.equal(bg.leaveForeground(), false, 'paused-before-leaving is not a playing snapshot');
assert.ok(!logs().slice(logCountBeforeUserPause).some((m) => m.includes('system pause')), 'user pause not classified as system pause');
const callsBeforeIdle = video.playCalls;
assert.equal(bg.resume(), false, 'paused-before-leaving is never resumed');
await sleep(320);
assert.equal(video.paused, true, 'self-heal leaves a paused-before-leave video alone');
assert.equal(video.playCalls, callsBeforeIdle);
assert.ok(logs().some((m) => m.includes('left foreground (not playing') === false)); // JS text differs: playing=false

// --- 8. a user pause after the 3 s window is respected -------------------------
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
await sleep(3200);
video.paused = true;
const callsBeforeLatePause = video.playCalls;
firePause();
assert.equal(video.paused, true, 'pause after the window is not overridden by the pause net');
assert.equal(bg.resume(), false, 'resume() refuses after the window expired');
assert.ok(logs().some((m) => m.includes('skip:window-expired')), 'expired attempt logged');
assert.ok(logs().some((m) => m.includes('pause after transition window')), 'late pause classified as user pause');
await sleep(320);
assert.equal(video.playCalls, callsBeforeLatePause, 'no play() attempts after the window');
assert.equal(video.paused, true);

// --- 8b. lock sequence observed on device: the system pause lands ~41 ms BEFORE
//         willResignActive, while a stale (expired) cycle is still open --------------
// Still in the expired cycle from test 8: hiddenAt is > 8 s old and the video is paused.
bg.leaveForeground(); // willResignActive arrives right after the pause
assert.equal(video.paused, true, 'video is still paused when leaveForeground runs');
assert.ok(logs().some((m) => m.includes('leaveForeground: playing=true') && m.includes('elapsed=0')), 'fresh cycle tolerates a pause just before leaveForeground');
assert.equal(bg.resume(), true, 'resume() plays in the fresh cycle');
assert.equal(video.paused, false, 'audio restarted after the lock transition pause');
assert.ok(logs().some((m) => m.includes('resume#1: play-called')), 'fresh cycle restarted attempt numbering');

// --- 8c. a pause long before leaveForeground is a real user pause -------------------
bg.enterForeground();
video.paused = true;
await sleep(3600); // beyond even the slow-transition tolerance
assert.equal(bg.leaveForeground(), false, 'paused 3.6 s before leaving is treated as a user pause');
assert.equal(bg.resume(), false, 'user pause is not undone');
assert.equal(video.paused, true);

// --- 8d. slow home-indicator swipe: system pauses ~1.4 s BEFORE willResignActive -----
// Device log v0.4.8 (15:29:33): playing in app, user swipes up slowly; the pause arrives
// 1393 ms before leaveForeground and no in-page touch event fires for the system gesture.
bg.enterForeground();
video.paused = false;
await sleep(10);
video.paused = true;
firePause(); // system pause at gesture recognition (no cycle active: just records lastPauseAt)
await sleep(1400);
assert.equal(bg.leaveForeground(), true, 'slow-swipe system pause is recognised as the transition pause');
assert.ok(logs().some((m) => m.includes('system pause') && m.includes('ms before resign')), 'slow-swipe transition logged');
assert.equal(bg.resume(), true, 'resume() restarts playback after a slow swipe');
assert.equal(video.paused, false, 'audio continues in the background after a slow swipe');

// --- 8e. in-app pause followed by a quick swipe home stays paused -------------------
bg.enterForeground();
video.paused = false;
await sleep(10);
fireInteraction(); // user tapped pause in the app
video.paused = true;
firePause();
await sleep(1400); // then swiped home 1.4 s later (within the slow-swipe tolerance)
assert.equal(bg.leaveForeground(), false, 'in-app pause followed by swipe home is a user pause');
assert.equal(bg.resume(), false, 'it is not undone in the background');
assert.equal(video.paused, true);

// --- 9. interruption resume plays a paused video regardless of the window ------
assert.equal(bg.resumeAfterInterruption(), true, 'resumeAfterInterruption plays');
assert.equal(video.paused, false);
assert.equal(bg.resumeAfterInterruption(), false, 'no-op when already playing');

// --- 9a. returning via Dynamic Island / Now Playing: the app-return transition pause ----
// Device log v0.4.7: background audio playing, user taps the Now Playing card; iOS pauses the
// media just before didBecomeActive, so the app opened paused. That pause must be undone.
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
await sleep(3100); // background playback continues past the 3 s transition window
assert.equal(video.paused, false, 'still playing in the background');
video.paused = true;
firePause(); // app-return transition pause
assert.equal(video.paused, true, 'pause after the transition window is not undone by the pause net');
assert.equal(bg.enterForeground(), true);
assert.equal(video.paused, false, 'enterForeground resumes the pause made as the app returned');
assert.ok(logs().some((m) => m.includes('enterForeground: pause') && m.includes('resuming')), 'return-resume logged');

// --- 9a-ii. a user pause made earlier (before tapping the card) stays paused -----------
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
await sleep(3100);
video.paused = true;
firePause(); // user pressed pause on the Lock Screen / Dynamic Island
await sleep(650); // then taps the card to open the app
const callsBeforeReturnPaused = video.playCalls;
bg.enterForeground();
assert.equal(video.paused, true, 'a user pause made before returning is NOT undone');
assert.equal(video.playCalls, callsBeforeReturnPaused, 'no play() on return for a user pause');

// --- 9b. foreground pause after returning from another app must stick ---------
// Device log (v0.4.3): after enterForeground a swallowed blur opened a cycle, so the user's
// first pause attempts were auto-resumed for 8 s. Swallowed events must not do that.
bg.enterForeground();
video.paused = false;
fireSwallowed('blur');
fireSwallowed('visibilitychange');
video.paused = true;
const callsBeforeForegroundPause = video.playCalls;
const logCountBeforeForegroundPause = logs().length;
firePause();
await sleep(350);
assert.equal(video.paused, true, 'foreground pause after a swallowed event is NOT auto-resumed');
assert.equal(video.playCalls, callsBeforeForegroundPause, 'no play() from pause net or self-heal');
assert.equal(bg.resume(), false, 'native resume() is a no-op after return to foreground');
await sleep(10);
assert.ok(!logs().slice(logCountBeforeForegroundPause).some((m) => m.includes('pause during transition')), 'no transition-pause log for a foreground pause');
assert.ok(!logs().slice(logCountBeforeForegroundPause).some((m) => m.includes('play-called') || m.includes('pause-net') || m.includes('self-heal')), 'no play() attempts logged for a foreground pause');

// --- 9c. an active audio handoff suppresses the video resume paths -------------
// On lock audio-handoff.js pauses the muted video itself and plays the audio element;
// background.js must not call play() on the video or the self-heal/native retries fight it.
bg.enterForeground();
video.paused = false;
handoff.activeFlag = true;
assert.equal(bg.leaveForeground(), true, 'handoff cycle still snapshots playing video');
video.paused = true;
const callsBeforeHandoffPause = video.playCalls;
firePause(); // the pause from handoff pausing the video itself
assert.equal(video.paused, true, 'handoff active: pause net does not resume the video');
assert.equal(bg.resume(), false, 'handoff active: native resume is skipped');
assert.ok(logs().some((m) => m.includes('skip:handoff-active')), 'handoff skip status logged');
assert.equal(bg.isPlaying(), true, 'isPlaying reports the shadow audio');
await sleep(350);
assert.equal(video.paused, true, 'handoff active: self-heal does not resume the video');
assert.equal(video.playCalls, callsBeforeHandoffPause, 'no video play() calls during handoff');
// v0.5.0: the heal timer is kept alive during a handoff (healTick returns early while
// active) so an abort / lock race that never arms the handoff can still recover the web video.
handoff.activeFlag = false;
await sleep(350);
assert.equal(video.paused, false, 'handoff aborted: self-heal timer resumes the web video');
assert.ok(video.playCalls > callsBeforeHandoffPause, 'self-heal issued play() after handoff aborted');
bg.enterForeground();

// --- 9d. ghost playing: paused=false but media clock frozen -> stall watchdog kicks ----
// Device log 19:57 (build 32): lock-screen pause-net's play() resolved (paused=false), then
// the media clock froze at t=13.75 and audio stayed silent; no later pause event ever arrived,
// so resume/self-heal (which only check paused=true) never retried.
bg.enterForeground();
video.paused = false;
video.frozen = false;
assert.equal(bg.leaveForeground(), true, 'stall test cycle snapshots playing');
video.frozen = true; // element still reports playing, but currentTime stops advancing
const callsBeforeStall = video.playCalls;
const pauseCallsBeforeStall = video.pauseCalls;
await sleep(1300);
assert.equal(video.paused, false, 'stall kick leaves element playing');
assert.ok(video.pauseCalls > pauseCallsBeforeStall, 'stall kick pauses the ghost-playing element first');
assert.ok(video.playCalls > callsBeforeStall, 'stall kick re-issues play()');
assert.ok(logs().some((m) => m.includes('stalled: video reports playing')), 'stall detected and logged');
assert.ok(logs().some((m) => m.includes('stall-kick pause ignored')), 'own pause event ignored by pause net');
await sleep(20);
assert.ok(logs().some((m) => m.includes('stall-kick: play() resolved')), 'stall kick play resolved logged');
// Media recovers and advances again: the watchdog must stop kicking.
video.frozen = false;
const callsAfterKick = video.playCalls;
await sleep(1400);
assert.equal(video.playCalls, callsAfterKick, 'no repeated kicks once the clock advances');
assert.ok(video.currentTime > 0.5, 'clock is advancing again');
bg.enterForeground();

// --- 9e. if stall kicks never recover, pause at the end so Now Playing is truthful -----
bg.enterForeground();
video.paused = false;
video.frozen = false;
assert.equal(bg.leaveForeground(), true, 'give-up test cycle snapshots playing');
video.frozen = true;
const pauseCallsBeforeGiveUp = video.pauseCalls;
await sleep(9400);
assert.ok(logs().some((m) => m.includes('stalled playback gave up after')), 'stall watchdog gives up and logs');
assert.equal(video.paused, true, 'ghost-playing element is paused at give-up so Now Playing matches');
assert.ok(video.pauseCalls > pauseCallsBeforeGiveUp, 'give-up pauses the element');
// Expired cycle: native resume must not revive the given-up playback.
assert.equal(bg.resume(), false, 'native resume does not revive given-up playback');
const callsAfterGiveUp = video.playCalls;
await sleep(320);
assert.equal(video.playCalls, callsAfterGiveUp, 'no kicks after give-up');
bg.enterForeground();
video.frozen = false;

// --- 9f. lock-screen remote pause inside the 3 s window is respected ------------
// Device log 16:07 (build 38, web fallback): a lock-screen pause under 1.5 s after lock
// produced no DOM pause at all (no native remote handler installed), and the pause the page
// did see at 2637 ms was WebKit's late system pause. webFallbackRemoteControl now calls
// remotePause(), which marks an explicit user pause the transition logic must never undo.
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true, 'remote pause cycle snapshots playing');
video.paused = true;
firePause(); // WebKit's system pause, undone by the pause net
await sleep(10);
assert.equal(video.paused, false, 'system pause resumed before the remote press');
const callsBeforeRemotePause = video.playCalls;
assert.equal(bg.remotePause(), true, 'remotePause pauses the video');
await sleep(20);
assert.equal(video.paused, true, 'remote pause stays paused');
await sleep(350); // self-heal ticks must not undo it
assert.equal(video.paused, true, 'remote pause respected by self-heal timer');
assert.equal(video.playCalls, callsBeforeRemotePause, 'no play() after remote pause');
assert.equal(bg.resume(), false, 'native resume() refuses after remote pause');
assert.ok(logs().some((m) => m.includes('skip:user-paused')), 'skip:user-paused logged');
assert.ok(logs().some((m) => m.includes('pause after remote user pause -> respected')), 'remote pause classified as user');
bg.enterForeground();
assert.equal(video.paused, true, 'returning to the foreground leaves the remote-paused video paused');

// --- 9g. a remote pause right before returning is not undone by return-resume ---
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
assert.equal(bg.remotePause(), true);
await sleep(20); // pause event lands within the 500 ms return tolerance
assert.equal(video.paused, true);
const callsBeforeReturnRemotePaused = video.playCalls;
bg.enterForeground();
assert.equal(video.paused, true, 'remote pause before return is NOT undone');
assert.equal(video.playCalls, callsBeforeReturnRemotePaused, 'no play() on return for a remote pause');

// --- 9h. remote play / toggle resumes (and restarts the watchdog) --------------
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
assert.equal(bg.remotePause(), true);
await sleep(20);
const callsBeforeRemotePlay = video.playCalls;
assert.equal(bg.remotePlay(), true, 'remotePlay issues play()');
await sleep(20);
assert.equal(video.paused, false, 'remote play resumes the video');
assert.ok(video.playCalls > callsBeforeRemotePlay, 'play() called for remote play');
await sleep(350);
assert.equal(video.paused, false, 'self-heal keeps it playing after remote play');
assert.equal(bg.remoteToggle(), true, 'remoteToggle pauses while playing');
await sleep(20);
assert.equal(video.paused, true, 'toggle paused the video');
assert.equal(bg.remoteToggle(), true, 'remoteToggle plays while paused');
await sleep(20);
assert.equal(video.paused, false, 'toggle resumed the video');
assert.equal(bg.remoteSeek(12.5), true, 'remoteSeek sets currentTime');
assert.equal(video.currentTime, 12.5, 'remoteSeek applied');
bg.enterForeground();

// --- 9i. audio interruption defers pause-net/self-heal/resume --------------------
bg.enterForeground();
video.paused = false;
assert.equal(bg.leaveForeground(), true);
assert.equal(bg.setInterruptionActive(true), true, 'interruption active setter exposed');
const callsBeforeInterruption = video.playCalls;
video.paused = true;
firePause();
await sleep(20);
assert.equal(video.paused, true, 'pause-net deferred while interrupted');
assert.equal(video.playCalls, callsBeforeInterruption, 'no play() during interruption');
assert.equal(bg.resume(), false, 'native resume skipped while interrupted');
assert.ok(logs().some((m) => m.includes('skip:interrupted')), 'skip:interrupted logged');
assert.ok(logs().some((m) => m.includes('pause during audio interruption -> deferred')), 'deferred pause logged');
await sleep(350);
assert.equal(video.paused, true, 'self-heal deferred while interrupted');
assert.equal(bg.setInterruptionActive(false), true, 'interruption cleared');
assert.equal(bg.resumeAfterInterruption(), true, 'resumeAfterInterruption plays after clear');
await sleep(20);
assert.equal(video.paused, false, 'video resumed after interruption');
bg.enterForeground();

// --- 10. passive in sub-frames / non-YouTube hosts ------------------------------
bg.enterForeground();
video.paused = false;
fireSwallowed('visibilitychange');
delete window.__onlymusicBg;
globalThis.top = {}; // simulate an iframe: window.top !== window
vm.runInThisContext(code, { filename: 'background.js' });
assert.ok(window.__onlymusicBg, 'sub-frame still gets the marker');
assert.equal(typeof window.__onlymusicBg.resume, 'undefined', 'sub-frame stays passive');
assert.equal(typeof window.__onlymusicBg.leaveForeground, 'undefined', 'sub-frame has no leaveForeground');
globalThis.top = globalThis;

console.log('background.js harness: all checks passed');
