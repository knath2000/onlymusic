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
  readyState: 4,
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

// The browser's own registry of media-button handlers.
const handlers = {};
Object.defineProperty(globalThis, 'navigator', {
  value: { mediaSession: { setActionHandler(action, fn) { handlers[action] = fn; } } },
  configurable: true,
});

const code = fs.readFileSync(process.argv[2], 'utf8');
vm.runInThisContext(code, { filename: 'music.js' });

assert.ok(messages.some((m) => m.type === 'scriptInstalled' && m.script === 'music' && m.version === '0.5.0'), 'scriptInstalled posted');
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

// What the lock screen shows.
const nowPlaying = () => JSON.parse(api.nowPlaying());
let now = nowPlaying();
assert.deepEqual(now, { videoId: 'abc12345678', title: 'Test Song', artist: 'Test Artist', artwork: '', duration: 180,
  elapsed: 42.5, rate: 1, playing: true, buffering: false, ended: false, endOfQueue: false, intent: false });
window.navigator.mediaSession.metadata = { title: 'Page title', artist: 'Page artist', artwork: [{ src: 'small' }, { src: 'large' }] };
window.__onlymusicBg = { shouldBePlaying: () => true };
now = nowPlaying();
assert.deepEqual([now.title, now.artist, now.artwork, now.intent], ['Page title', 'Page artist', 'large', true], "the page's metadata comes first");
delete window.navigator.mediaSession.metadata;
delete window.__onlymusicBg;
const savedApi = { ...playerApi };
for (const [code, expected] of [[0, [false, false, true]], [2, [false, false, false]], [3, [true, true, false]], [-1, [true, false, false]]]) {
  playerApi.getPlayerState = () => code;
  now = nowPlaying();
  assert.deepEqual([now.playing, now.buffering, now.ended], expected, 'player state ' + code);
}
playerApi.getCurrentTime = () => 0;
assert.equal(nowPlaying().elapsed, 0, "a new track doesn't show the old position");
playerApi.getVideoData = () => ({});
document.title = 'Fallback - YouTube Music';
assert.equal(nowPlaying().title, 'Fallback', 'document title last');
Object.assign(playerApi, savedApi);
assert.equal(api.currentTime(), 42.5);

// Page crash recovery.
assert.equal(api.restore('another1234', 5, true), false, 'not loaded yet');
assert.equal(calls.seekTo, 12.5);
const playsBefore = calls.playVideo;
const pausesBefore = calls.pauseVideo;
assert.equal(api.restore('abc12345678', 20, true), true);
assert.deepEqual([calls.seekTo, calls.playVideo, calls.pauseVideo], [20, playsBefore + 1, pausesBefore]);
assert.equal(api.restore('abc12345678', 21, false), true);
assert.deepEqual([calls.seekTo, calls.playVideo, calls.pauseVideo], [21, playsBefore + 1, pausesBefore + 1]);

// streamProbe describes the page's audio streams without giving away any address.
const SECRET = 'https://r1.googlevideo.com/secret';
const probe = (response) => {
  playerApi.getPlayerResponse = () => response;
  const text = api.streamProbe();
  assert.ok(!/https?:|googlevideo|secret/.test(text), 'no address in the probe');
  return JSON.parse(text);
};
const audio = (itag, extra) => ({ itag, mimeType: 'audio/mp4; codecs="mp4a.40.2"', ...extra });
const videoDetails = { videoId: 'abc12345678', musicVideoType: 'MUSIC_VIDEO_TYPE_ATV' };

window.__onlymusicAds = { adVideos: ['abc12345678'] };
let found = probe({ videoDetails, streamingData: {
  hlsManifestUrl: SECRET,
  adaptiveFormats: [audio(140, { url: SECRET }), audio(141, { signatureCipher: 's=1&url=' + SECRET }),
    { itag: 137, mimeType: 'video/mp4', url: SECRET }],
} });
assert.deepEqual(found, { videoId: 'abc12345678', matches: true, trackType: 'MUSIC_VIDEO_TYPE_ATV',
  audioFormats: 2, direct: [140], ciphered: [141], hls: true, sabr: false, ads: true });

delete window.__onlymusicAds;
found = probe({ videoDetails, streamingData: { serverAbrStreamingUrl: SECRET, adaptiveFormats: [audio(140), audio(251)] } });
assert.deepEqual([found.audioFormats, found.direct, found.ciphered, found.hls, found.sabr, found.ads],
  [2, [], [], false, true, false], 'SABR-only');

assert.equal(probe({ videoDetails: { videoId: 'previous123' } }).matches, false, 'stale response');
assert.equal(probe(null).matches, false, 'no response yet');
const loaded = JSON.parse(api.loadedTrack());
assert.deepEqual([loaded.page.videoId, loaded.title, loaded.artist], ['abc12345678', 'Test Song', 'Test Artist']);
playerApi.getVideoData = () => ({});
assert.equal(api.loadedTrack(), '', 'nothing loaded');
Object.assign(playerApi, savedApi);

// Next and previous tell background.js that playback is wanted.
let skips = 0;
window.__onlymusicBg = { remoteSkip() { skips += 1; } };
api.remoteNext();
api.remotePrevious();
assert.equal(skips, 2);

// Hand-over to the native player and back.
const handoff = window.__onlymusicHandoff;
const bgCalls = [];
window.__onlymusicBg = {
  remotePause() { bgCalls.push('pause'); return true; },
  remotePlay() { bgCalls.push('play'); return true; },
  remoteSkip() { bgCalls.push('skip'); return true; },
};
const ID = 'abc12345678';
const pagePlays = (target = video) => listeners.play.forEach((fn) => fn({ target }));
const reports = () => messages.filter((m) => m.type === 'pagePlaying');

assert.equal(api.yieldToNative('another1234'), '', 'wrong track is not handed over');
playerApi.getPresentingPlayerType = () => 2;
assert.equal(api.yieldToNative(ID), '', 'not during an ad');
playerApi.getPresentingPlayerType = () => 1;
assert.equal(handoff.active(), false);
assert.deepEqual(bgCalls, [], 'a refused hand-over leaves the page playing');

video.readyState = 1;
assert.equal(api.yieldToNative(ID), 'wait', 'the position reads 0 while the page reloads');
assert.equal(handoff.active(), false);
video.readyState = 4;

pagePlays();
assert.equal(reports().length, 0, 'page play is only reported while native is active');
const pagePlayHandler = () => {};
window.navigator.mediaSession.setActionHandler('play', pagePlayHandler);
assert.equal(handlers.play, pagePlayHandler, 'untouched while the page has the sound');
assert.equal(JSON.parse(api.yieldToNative(ID)).time, 42.5);
assert.deepEqual([handoff.active(), handoff.isPlaying(), bgCalls.pop()], [true, true, 'pause']);
assert.equal(api.yieldToNative(ID), '', 'only one hand-over at a time');
api.setNativePlaying(false);
assert.equal(handoff.isPlaying(), false);

pagePlays({});
assert.equal(reports().length, 0, 'other media are ignored');
// Media buttons that reach the page go to native, and the page's own handlers come back after.
const commands = () => messages.filter((m) => m.type === 'nativeCommand');
handlers.play();
assert.deepEqual(commands().pop(), { type: 'nativeCommand', action: 'play', time: 0 });
handlers.seekto({ seekTime: 33 });
assert.equal(commands().pop().time, 33);
const latePageHandler = () => {};
window.navigator.mediaSession.setActionHandler('pause', latePageHandler);
handlers.pause();
assert.equal(commands().pop().action, 'pause', 'the page cannot take a button back while native is active');
bgCalls.length = 0;
pagePlays();
assert.deepEqual(reports().pop(), { type: 'pagePlaying', videoId: ID, untouched: true });
assert.deepEqual([handoff.active(), bgCalls.pop()], [true, 'pause'], "the page's play button leaves native in charge");

// The iPhone ignored that pause: it is repeated until the page stays paused.
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const realPause = video.pause;
const reported = reports().length;
let ignored = 0;
video.paused = false;
video.pause = () => { if (++ignored > 3) { video.paused = true; } };
await wait(250);
video.currentTime = 42.8;
pagePlays();
assert.equal(reports().length, reported, 'the page restarting itself is not another press');
await wait(1000);
assert.deepEqual([video.paused, ignored, handoff.active()], [true, 4, true], 'paused after a few tries, then left alone');
assert.equal(reports().length, reported);

// It ran on a little; the next press still counts as its play button.
video.currentTime = 43.6;
video.paused = false;
pagePlays();
assert.equal(reports().pop().untouched, true, 'measured from where it stopped');

// A page that won't pause gets the sound back instead of running under native.
video.pause = () => {};
await wait(2500);
assert.equal(reports().pop().untouched, false, 'never paused');

// Another track picked while the page is being paused.
video.currentTime = 42.8;
pagePlays();
const heldTrack = playerApi.getVideoData;
playerApi.getVideoData = () => ({ video_id: 'another1234' });
await wait(250);
assert.deepEqual(reports().pop(), { type: 'pagePlaying', videoId: 'another1234', untouched: false });
playerApi.getVideoData = heldTrack;
video.pause = realPause;
bgCalls.length = 0;
video.currentTime = 3;
pagePlays();
assert.equal(reports().pop().untouched, false, 'moved by the user or a new track');
assert.equal(bgCalls.length, 0, 'the page keeps playing there');
video.currentTime = 42.5;
const sameTrack = playerApi.getVideoData;
playerApi.getVideoData = () => ({ video_id: 'another1234' });
pagePlays();
assert.equal(reports().pop().untouched, false, 'another track at the same time');
assert.equal(bgCalls.length, 0);
playerApi.getVideoData = sameTrack;

assert.equal(api.resumeFromNative(ID, 60, true), true);
assert.deepEqual([handoff.active(), calls.seekTo, bgCalls.pop()], [false, 60, 'play']);
assert.deepEqual([handlers.play, handlers.pause, handlers.seekto], [pagePlayHandler, latePageHandler, null]);
api.yieldToNative(ID); bgCalls.length = 0;
api.resumeFromNative(ID, 70, false);
assert.deepEqual([calls.seekTo, bgCalls.length], [70, 0], 'a paused return stays paused');
api.yieldToNative(ID); bgCalls.length = 0;
api.resumeFromNative(ID, null, true);
assert.equal(calls.seekTo, 70, 'no seek when the page keeps its position');
api.yieldToNative(ID); bgCalls.length = 0;
assert.equal(api.resumeFromNative('another1234', 5, true), false);
assert.deepEqual([handoff.active(), calls.seekTo, bgCalls.length], [false, 70, 0], 'another track is left alone');
api.yieldToNative(ID);
const nextBefore = calls.nextVideo;
assert.equal(api.skipFromNative(true), true);
assert.deepEqual([handoff.active(), calls.nextVideo, bgCalls.pop()], [false, nextBefore + 1, 'skip']);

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
