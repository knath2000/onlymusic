// Race tests for Onlymusic/Scripts/background.js with a fake clock: each case gets a fresh page.
// Run: node scripts/tests/background-races.test.mjs Onlymusic/Scripts/background.js
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const code = fs.readFileSync(process.argv[2], 'utf8');

function page() {
  let now = 1_000_000;
  let nextId = 1;
  const timers = new Map();
  const docListeners = {};
  const addTimer = (fn, ms, every) => {
    timers.set(nextId, { fn, at: now + (ms || 0), every });
    return nextId++;
  };
  // Runs due timers in time order while moving the clock forward.
  function advance(ms) {
    const end = now + ms;
    for (;;) {
      let due = null;
      for (const [id, t] of timers) if (t.at <= end && (!due || t.at < due[1].at)) due = [id, t];
      if (!due) break;
      const [id, t] = due;
      now = Math.max(now, t.at);
      if (t.every) t.at = now + t.every; else timers.delete(id);
      t.fn();
    }
    now = end;
  }
  const emit = (type, target) => { for (const fn of docListeners[type] || []) fn({ type, target }); };

  const video = {
    tagName: 'VIDEO', paused: false, ended: false, currentTime: 10, readyState: 4, playCalls: 0,
    play() {
      this.playCalls += 1;
      this.paused = false;
      this.ended = false;
      addTimer(() => emit('playing', this), 0);
      return Promise.resolve();
    },
    pause() {
      this.paused = true;
      addTimer(() => emit('pause', this), 0);
    },
  };

  // Playback moves the media clock, so the stall watchdog stays quiet.
  addTimer(() => { if (!video.paused && !video.ended) video.currentTime += 0.1; }, 100, 100);

  class FakeDocument {
    addEventListener(type, fn) { (docListeners[type] ||= []).push(fn); }
    querySelector() { return video; }
  }
  const sandbox = {
    location: { hostname: 'music.youtube.com' },
    Document: FakeDocument,
    document: new FakeDocument(),
    addEventListener() {},
    setTimeout: (fn, ms) => addTimer(fn, ms),
    setInterval: (fn, ms) => addTimer(fn, ms, ms),
    clearTimeout: (id) => timers.delete(id),
    clearInterval: (id) => timers.delete(id),
    Date: { now: () => now },
  };
  sandbox.window = sandbox;
  sandbox.top = sandbox;
  vm.runInNewContext(code, sandbox, { filename: 'background.js' });

  return {
    bg: sandbox.__onlymusicBg,
    video,
    window: sandbox,
    advance,
    click() { emit('click', video); },
    // A pause made by the system or WebKit: state flips, then the DOM event arrives.
    systemPause() { video.paused = true; emit('pause', video); },
    tapPause() { emit('click', video); this.systemPause(); },
  };
}

const cases = {
  '#2 tap pause then lock at once stays paused'() {
    const p = page();
    p.tapPause();
    p.advance(200);
    assert.equal(p.bg.leaveForeground(), false);
    p.advance(1000);
    p.bg.resume();
    assert.equal(p.video.paused, true);
  },
  '#2 pick a song then lock still keeps playing'() {
    const p = page();
    p.click();
    p.advance(600);
    p.systemPause();
    assert.equal(p.bg.leaveForeground(), true);
    p.advance(300);
    assert.equal(p.video.paused, false);
  },
  '#3 headphones removed just after lock stays paused'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(500);
    p.systemPause();
    p.bg.outputLost();
    p.advance(100);
    p.systemPause();
    p.advance(3000);
    p.bg.resume();
    assert.equal(p.video.paused, true);
  },
  '#3 headphones removed just before lock stays paused'() {
    const p = page();
    p.bg.outputLost();
    p.advance(300);
    assert.equal(p.bg.leaveForeground(), false);
    p.advance(1000);
    assert.equal(p.video.paused, true);
  },
  '#4 the interruption survives resign and return'() {
    const p = page();
    p.systemPause();
    p.bg.setInterruptionActive(true);
    p.bg.leaveForeground();
    p.bg.resume();
    p.advance(1000);
    p.bg.enterForeground();
    p.bg.leaveForeground();
    p.advance(1000);
    p.bg.resume();
    assert.equal(p.video.paused, true);
  },
  '#5 a call that paused the video first still resumes'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(5000);
    p.systemPause();
    p.advance(100);
    assert.equal(p.bg.setInterruptionActive(true), true);
    p.bg.setInterruptionActive(false);
    assert.equal(p.bg.resumeAfterInterruption(), true);
  },
  '#5 a user pause is not reported as playing'() {
    const p = page();
    p.tapPause();
    p.advance(500);
    assert.equal(p.bg.setInterruptionActive(true), false);
  },
  '#6 pausing during a call sticks'() {
    const p = page();
    p.bg.leaveForeground();
    assert.equal(p.bg.setInterruptionActive(true), true);
    p.systemPause();
    p.bg.remotePause();
    p.bg.leaveForeground();
    p.bg.setInterruptionActive(false);
    assert.equal(p.bg.resumeAfterInterruption(), false);
    assert.equal(p.video.paused, true);
  },
  '#7 a late pause waits for the interruption'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(2100);
    p.systemPause();
    assert.equal(p.video.paused, true, 'not replayed at once');
    p.bg.resume();
    assert.equal(p.video.paused, true, 'native resume waits too');
    p.advance(100);
    p.bg.setInterruptionActive(true);
    p.advance(1000);
    assert.equal(p.video.paused, true);
  },
  '#7 early pauses are still replayed instantly, late ones on the next tick'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(1521);
    p.systemPause();
    assert.equal(p.video.paused, false);
    p.advance(679);
    p.systemPause();
    p.advance(600);
    assert.equal(p.video.paused, false);
  },
  '#7 an interruption right after a replay pauses again'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(500);
    p.systemPause();
    assert.equal(p.video.paused, false);
    p.advance(400);
    assert.equal(p.bg.setInterruptionActive(true), true);
    p.advance(2000);
    assert.equal(p.video.paused, true);
  },
  '#15 seek and play go through the player API'() {
    const p = page();
    const calls = [];
    p.window.__onlymusic = {
      seek(t) { calls.push(['seek', t]); return true; },
      play() { calls.push(['play']); return true; },
    };
    p.video.paused = true;
    p.video.ended = true;
    assert.equal(p.bg.remoteSeek(42), true);
    assert.equal(p.bg.remotePlay(), true);
    assert.deepEqual(calls, [['seek', 42], ['play']]);
    assert.equal(p.video.currentTime, 10);
  },
  'native playback: locking leaves the web player paused, and it can take over again'() {
    const p = page();
    let active = true;
    p.window.__onlymusicHandoff = { active: () => active, isPlaying: () => active };
    p.bg.remotePause();
    p.advance(5000);
    p.bg.leaveForeground();
    p.advance(1000);
    assert.equal(p.bg.resume(), false);
    p.advance(5000);
    assert.equal(p.video.paused, true);
    assert.equal(p.bg.isPlaying(), true, 'native counts as playing');
    assert.equal(p.bg.shouldBePlaying(), false, 'the web track guard stays out of it');
    active = false;
    p.bg.remotePlay();
    p.advance(1000);
    assert.equal(p.video.paused, false);
    assert.equal(p.bg.shouldBePlaying(), true);
  },
  '#9 play after locking while paused counts as playing'() {
    const p = page();
    p.tapPause();
    p.advance(2000);
    p.bg.leaveForeground();
    assert.equal(p.bg.shouldBePlaying(), false);
    p.advance(20000);
    p.bg.remotePlay();
    assert.equal(p.bg.shouldBePlaying(), true);
  },
  '#13 a track end keeps the intent, a late pause drops it'() {
    const p = page();
    p.bg.leaveForeground();
    p.advance(20000);
    p.video.ended = true;
    p.systemPause();
    assert.equal(p.bg.shouldBePlaying(), true);
    p.video.ended = false;
    p.systemPause();
    assert.equal(p.bg.shouldBePlaying(), false);
  },
};

let failed = 0;
for (const [name, run] of Object.entries(cases)) {
  try {
    run();
  } catch (error) {
    failed += 1;
    console.error('FAIL ' + name + ': ' + error.message.split('\n')[0]);
  }
}
if (failed) process.exit(1);
console.log(`background races harness: all ${Object.keys(cases).length} checks passed`);
