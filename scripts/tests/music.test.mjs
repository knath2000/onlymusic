// Node harness for Onlymusic/Scripts/music.js (docs/USERSCRIPTS.md §3).
// Run: node scripts/tests/music.test.mjs Onlymusic/Scripts/music.js
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const messages = [];
const listeners = {};
const calls = { nextVideo: 0, previousVideo: 0, seekTo: null, playVideo: 0, pauseVideo: 0, yesClicks: 0, noClicks: 0 };

const yesButton = {
  textContent: 'Yes',
  getAttribute() { return 'Yes'; },
  click() { calls.yesClicks += 1; },
};
const noButton = {
  textContent: 'No',
  getAttribute() { return 'No'; },
  click() { calls.noClicks += 1; },
};
// Confirm dialogs that must be left alone, plus one with both text and aria-label set.
const button = (text, aria) => ({
  textContent: text,
  clicks: 0,
  getAttribute() { return aria; },
  click() { this.clicks += 1; },
});
const confirmDialog = (text, buttons) => ({
  isConnected: true,
  tagName: 'YT-CONFIRM-DIALOG-RENDERER',
  textContent: text,
  querySelectorAll() { return buttons; },
});
const deleteButtons = [button('Cancel', 'Cancel'), button('Delete', 'Delete')];
const okButtons = [button('OK', 'OK'), button('Yes', 'Yes')];
const listenButton = button('Continue listening', 'Continue listening');
const extraDialogs = [
  confirmDialog('Delete playlist?', deleteButtons),
  confirmDialog('Remove all downloads?', okButtons),
  confirmDialog('Still listening?', [listenButton]),
];

const dialog = {
  isConnected: true,
  tagName: 'YTMUSIC-YOU-THERE-RENDERER',
  querySelectorAll() { return [noButton, yesButton]; },
};

const playerApi = {
  getPlayerState() { return 1; },
  getCurrentTime() { return 42.5; },
  getDuration() { return 180; },
  getVideoData() { return { video_id: 'abc12345678', title: 'Test Song', author: 'Test Artist' }; },
  playVideo() { calls.playVideo += 1; },
  pauseVideo() { calls.pauseVideo += 1; },
  seekTo(t) { calls.seekTo = t; },
  nextVideo() { calls.nextVideo += 1; },
  previousVideo() { calls.previousVideo += 1; },
};

const video = {
  tagName: 'VIDEO',
  paused: false,
  ended: false,
  currentTime: 42.5,
  duration: 180,
  playbackRate: 1,
  play() { return Promise.resolve(); },
  pause() {},
};

const document = {
  readyState: 'complete',
  documentElement: {},
  addEventListener(type, fn) { (listeners[type] ||= []).push(fn); },
  querySelector(sel) {
    if (sel.includes('ytmusic-player') && !sel.includes('player-bar') && !sel.includes('controls')) return { playerApi };
    if (sel.includes('video')) return video;
    return null;
  },
  querySelectorAll(sel) {
    if (sel.includes('ytmusic-you-there-renderer')) return [dialog, ...extraDialogs];
    return [];
  },
};

globalThis.window = globalThis;
globalThis.location = { hostname: 'music.youtube.com', href: 'https://music.youtube.com/' };
globalThis.top = globalThis;
globalThis.document = document;
globalThis.window.webkit = { messageHandlers: { onlymusic: { postMessage: (m) => messages.push(m) } } };

const code = fs.readFileSync(process.argv[2], 'utf8');
vm.runInThisContext(code, { filename: 'music.js' });

assert.ok(messages.some((m) => m.type === 'scriptInstalled' && m.script === 'music' && m.version === '0.2.0'), 'scriptInstalled posted');
const api = window.__onlymusic;
assert.ok(api, 'api global set');
assert.equal(api.hasPlayerApi(), true, 'playerApi found');

const s = api.getState();
assert.equal(s.videoId, 'abc12345678');
assert.equal(s.title, 'Test Song');
assert.equal(s.playing, true);
assert.equal(s.hasPlayerApi, true);

assert.equal(api.play(), true);
assert.equal(calls.playVideo, 1);
assert.equal(api.pause(), true);
assert.equal(calls.pauseVideo, 1);
assert.equal(api.seek(12.5), true);
assert.equal(calls.seekTo, 12.5);
assert.equal(api.remoteNext(), true);
assert.equal(calls.nextVideo, 1);
assert.equal(api.remotePrevious(), true);
assert.equal(calls.previousVideo, 1);

// The idle prompt is clicked by its affirmative button on the next sweep.
await new Promise((resolve) => setTimeout(resolve, 2300));
assert.equal(calls.yesClicks >= 1, true, 'affirmative button clicked');
assert.equal(calls.noClicks, 0, 'negative button untouched');
assert.ok([...deleteButtons, ...okButtons].every((b) => b.clicks === 0), 'other confirm dialogs untouched');
assert.ok(listenButton.clicks >= 1, 'label matched when text and aria-label are both set');
assert.ok(messages.some((m) => m.type === 'log' && m.script === 'music' && /auto-continued/.test(m.message)), 'auto-continue logged');

// The heartbeat keeps YouTube Music's idle timer fresh.
const before = window._lact;
window._lact = 0;
await new Promise((resolve) => setTimeout(resolve, 20));
assert.equal(typeof before, 'number', '_lact was set');
assert.ok(messages.some((m) => m.type === 'player' && m.event === 'videoChanged'), 'state reporter posted a player event');

// Outside music.youtube.com the module only announces itself.
delete window.__onlymusic;
globalThis.location = { hostname: 'example.com' };
vm.runInThisContext(code, { filename: 'music.js' });
assert.equal(typeof window.__onlymusic.play, 'undefined', 'non-music host stays passive');

console.log('music.js harness: all checks passed');
process.exit(0);
