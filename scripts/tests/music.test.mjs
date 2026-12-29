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

// YouTube Music's full and mini player bars, in page order; absent until a test puts them there.
let bars = [];
const store = { playing: false };
const makeBar = (barApi) => {
  const control = { playerApi: barApi, time: 0, dragging: false, get playing() { return store.playing; },
    onVideoProgress(time) { if (!this.dragging) { this.time = time; } } };
  return { polymerController: control, dispatch(action) { if (action.type === 'SET_IS_PLAYING') { store.playing = action.payload; } } };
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
    if (sel.includes('ytmusic-player-controls')) return bars;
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

assert.ok(messages.some((m) => m.type === 'scriptInstalled' && m.script === 'music' && m.version === '0.7.0'), 'scriptInstalled posted');
const api = window.__onlymusic;
assert.ok(api, 'api global set');
assert.equal(api.hasPlayerApi(), true, 'playerApi found');

const s = api.getState();
assert.equal(s.videoId, 'abc12345678');
assert.equal(s.title, 'Test Song');
assert.equal(s.playing, true);
assert.equal(s.hasPlayerApi, true);
assert.equal(s.started, true);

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
  elapsed: 42.5, rate: 1, playing: true, buffering: false, ended: false, endOfQueue: false, ad: false, intent: false });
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
assert.equal(api.updateNative(false, 50), false, 'no player bar to show it in');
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

// Native played on from its own queue: the page loads that song before it gets the sound.
{
  const loaded = playerApi.getVideoData;
  const keys = [];
  let id = ID;
  playerApi.getVideoData = () => ({ video_id: id });
  window.__onlymusicPlayer = { play: (key) => { keys.push(key); return key !== 'q9:gone'; } };
  api.yieldToNative(ID); bgCalls.length = 0; calls.seekTo = null;
  assert.equal(api.takeSong('q3:later123456', 'later123456', 60, true), true);
  assert.deepEqual([handoff.active(), keys], [false, ['q3:later123456']]);
  await wait(250);
  assert.deepEqual([calls.seekTo, bgCalls], [null, ['skip']], 'waits for the song');
  id = 'version2345';
  video.readyState = 1;
  await wait(250);
  assert.equal(calls.seekTo, null, 'and until it can be moved');
  video.readyState = 4;
  await wait(250);
  assert.deepEqual([calls.seekTo, bgCalls.pop()], [60, 'play'], "also if it is the song's other version");
  id = ID;
  api.yieldToNative(ID); bgCalls.length = 0; calls.seekTo = null;
  api.takeSong('q3:later123456', 'later123456', 0, false);
  id = 'later123456';
  await wait(250);
  assert.deepEqual([calls.seekTo, bgCalls.pop()], [null, 'pause'], 'from the start, and paused as native was');
  id = ID;
  api.yieldToNative(ID); bgCalls.length = 0;
  assert.equal(api.takeSong('q9:gone', 'gone', 0, true), false, 'a song the page no longer has');
  assert.equal(api.takeSong(`q0:${ID}`, ID, 33, true), true);
  assert.deepEqual([calls.seekTo, bgCalls.pop()], [33, 'play'], 'the song it still has loaded');

  // It couldn't be heard: native goes on, and a song that loads late stays quiet.
  api.takeSong('q3:later123456', 'later123456', 60, true);
  calls.seekTo = null; bgCalls.length = 0;
  assert.equal(api.holdForNative(), ID);
  assert.deepEqual([handoff.active(), bgCalls], [true, ['pause']]);
  id = 'later123456';
  await wait(250);
  assert.deepEqual([calls.seekTo, bgCalls.length], [null, 1]);
  id = ID;
  api.resumeFromNative(ID, null, false);
  playerApi.getVideoData = loaded;
  delete window.__onlymusicPlayer;
}
playerApi.getPresentingPlayerType = () => 2;
assert.equal(JSON.parse(api.nowPlaying()).ad, true, 'an ad is reported');
playerApi.getPresentingPlayerType = () => 1;

// The page's player bar shows native and controls it.
const barCalls = [];
const makeBarApi = () => ({
  playVideo() { barCalls.push('play'); },
  pauseVideo() { barCalls.push('pause'); },
  seekTo(t) { barCalls.push(t); },
});
const barApi = makeBarApi();
const barOriginals = { ...barApi };
// The first mini bar is a hidden one inside the full player.
const [, full, mini] = bars = [makeBar(barApi), makeBar(barApi), makeBar(barApi)];
assert.equal(api.updateNative(true, 9), false, 'nothing to show while the page has the sound');
assert.deepEqual([store.playing, full.polymerController.time], [false, 0]);
const sent = () => commands().length;
let before0 = sent();
barApi.pauseVideo();
assert.deepEqual([barCalls.pop(), sent()], ['pause', before0], 'the bar is untouched while the page has the sound');

video.paused = true;
api.yieldToNative(ID);
assert.deepEqual([store.playing, ...bars.map((bar) => bar.polymerController.time)], [true, 42.5, 42.5, 42.5], 'shown at once, in every bar');
assert.equal(api.updateNative(true, 61.2), true);
assert.deepEqual([full.polymerController.time, mini.polymerController.time], [61.2, 61.2]);
store.playing = false;
listeners.pause.forEach((fn) => fn({ target: video }));
await wait(100);
assert.equal(store.playing, true, "the page's own pause doesn't stay in the bar");
api.updateNative(true, null);
assert.equal(full.polymerController.time, 61.2, 'an unknown position changes nothing');

barApi.pauseVideo();
assert.deepEqual(commands().pop(), { type: 'nativeCommand', action: 'pause', time: 0, bar: true });
barApi.playVideo();
assert.deepEqual(commands().pop(), { type: 'nativeCommand', action: 'play', time: 0, bar: true });
barApi.seekTo(120, true);
assert.deepEqual(commands().pop(), { type: 'nativeCommand', action: 'seekto', time: 120, bar: true });
assert.equal(full.polymerController.time, 120, 'the target shows at once');
before0 = sent();
barApi.seekTo(NaN);
assert.equal(sent(), before0);
assert.deepEqual(barCalls, [], 'the page itself never moved');
full.polymerController.dragging = true;
api.updateNative(true, 125);
assert.deepEqual([full.polymerController.time, mini.polymerController.time], [120, 125], 'a drag is left alone');
full.polymerController.dragging = false;
api.updateNative(false, 126);
assert.equal(store.playing, false, 'paused natively');

// Another track is the page's business.
playerApi.getVideoData = () => ({ video_id: 'another1234' });
assert.equal(api.updateNative(true, 130), false);
assert.deepEqual([store.playing, full.polymerController.time], [false, 126]);
barApi.playVideo();
assert.deepEqual([barCalls.pop(), sent()], ['play', before0]);
playerApi.getVideoData = sameTrack;

// Every way back gives the bar its own calls and state again.
const restored = () => ['playVideo', 'pauseVideo', 'seekTo'].every((name) => barApi[name] === barOriginals[name]);
for (const [name, back] of [['resume', () => api.resumeFromNative(ID, 70, false)], ['page position', () => api.resumeFromNative(ID, null, true)],
  ['next', () => api.skipFromNative(true)], ['another track', () => api.resumeFromNative('another1234', 5, true)]]) {
  if (!handoff.active()) { api.yieldToNative(ID); }
  assert.equal(restored(), false, name);
  back();
  assert.deepEqual([restored(), store.playing], [true, false], name);
}

// The page is muted while native has the sound, so that WebKit leaves the lock screen to native.
// Not before native is known as playing: iOS would leave the lock screen empty.
const yieldMuted = async () => {
  api.yieldToNative(ID);
  await wait(850);
  api.updateNative(true, 10);
  assert.equal(video.muted, true);
};
for (const was of [false, true]) {
  video.muted = was;
  api.yieldToNative(ID);
  api.updateNative(true, 10);
  assert.equal(video.muted, was, 'not at once');
  await wait(850);
  api.updateNative(false, 10);
  assert.equal(video.muted, was, 'not while native is paused');
  api.updateNative(true, 10);
  assert.equal(video.muted, true);
  video.muted = false;
  api.updateNative(true, 10);
  assert.equal(video.muted, true, 'muted again if the page undoes it');
  api.resumeFromNative(ID, 10, false);
  assert.equal(video.muted, was, 'back as it was');
}
video.muted = false;
await yieldMuted();
api.skipFromNative(true);
assert.equal(video.muted, false, 'audible for the next track');
await yieldMuted();
video.currentTime = 3;
pagePlays();
assert.equal(video.muted, false, 'audible as soon as the page is played elsewhere');
video.currentTime = 42.5;
api.resumeFromNative(ID, null, true);

// Where the bar uses the same player object as we do, our own calls still reach the page.
bars = [makeBar(playerApi)];
api.yieldToNative(ID);
before0 = sent();
const ownPauses = calls.pauseVideo;
api.pause();
assert.deepEqual([calls.pauseVideo, sent()], [ownPauses + 1, before0], 'our pause is not a press');
playerApi.pauseVideo();
assert.deepEqual([calls.pauseVideo, commands().pop().action], [ownPauses + 1, 'pause'], 'the bar is');
api.resumeFromNative(ID, 80, true);
assert.equal(calls.seekTo, 80, 'the page got its own calls back before it was moved');

// A changed page: native carries on, and the bar is reported as not connected.
bars = [{ polymerController: {} }];
api.yieldToNative(ID);
assert.deepEqual([handoff.active(), api.updateNative(true, 5)], [true, false]);
api.resumeFromNative(ID, 5, false);
bars = [];
video.paused = false;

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
