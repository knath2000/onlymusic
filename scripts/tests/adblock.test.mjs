import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const messages = [];
globalThis.window = globalThis;
globalThis.location = { hostname: 'm.youtube.com' };
globalThis.document = {
  readyState: 'complete',
  body: {},
  addEventListener() {},
  querySelector() { return null; },
  querySelectorAll() { return []; },
};
globalThis.MutationObserver = class { observe() {} };

function makeResponse(url, bodyObj) {
  const text = JSON.stringify(bodyObj);
  return {
    ok: true, status: 200, statusText: 'OK', url,
    headers: new Headers({ 'content-type': 'application/json; charset=utf-8', 'content-length': String(text.length) }),
    clone() { return { text: async () => text }; },
    json: async () => JSON.parse(text),
  };
}
const untouched = makeResponse('https://www.youtube.com/youtubei/v1/player', { adPlacements: ['original'] });
globalThis.fetch = async (url) => {
  if (String(url).includes('/untouched')) return untouched;
  return makeResponse(String(url), {
    adPlacements: [{ adPlacementRenderer: {} }],
    playerAds: [{ playerLegacyDesktopWatchAdsRenderer: {} }],
    adSlots: [{ adSlotRenderer: {} }],
    adBreakHeartbeatParams: 'token',
    auxiliaryUi: { messageRenderers: { upsellDialogRenderer: { x: 1 }, keepMe: { y: 2 } } },
    streamingData: { formats: [{ itag: 18 }], serverStitchedAd: true },
    videoDetails: { videoId: 'abc123', title: 'Example' },
  });
};
globalThis.window.webkit = { messageHandlers: { onlymusic: { postMessage: (m) => messages.push(m) } } };

const code = fs.readFileSync(process.argv[2], 'utf8');
vm.runInThisContext(code, { filename: 'adblock.js' });

assert.ok(messages.some((m) => m.type === 'scriptInstalled' && m.script === 'adblock'), 'scriptInstalled posted');
assert.ok(window.__onlymusicAds, 'state global set');
const state = () => window.__onlymusicAds;

// 1. JSON.parse prunes a player response
const player = JSON.parse(JSON.stringify({
  adPlacements: [1], playerAds: [2], adSlots: [3], adBreakHeartbeatParams: 'x',
  auxiliaryUi: { messageRenderers: { upsellDialogRenderer: {}, otherRenderer: { keep: true } } },
  streamingData: { formats: ['f'], serverStitchedAd: true }, videoDetails: { videoId: 'v' },
}));
for (const k of ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams']) assert.equal(player[k], undefined, k + ' pruned');
assert.equal(player.auxiliaryUi.messageRenderers.upsellDialogRenderer, undefined);
assert.deepEqual(player.auxiliaryUi.messageRenderers.otherRenderer, { keep: true });
assert.deepEqual(player.streamingData.formats, ['f']);
assert.equal(player.videoDetails.videoId, 'v');
assert.equal(state().ssai, true, 'ssai marker detected');
const prunedAfterPlayer = state().pruned, blockedAfterPlayer = state().blocked;
assert.equal(prunedAfterPlayer, 1);
assert.equal(blockedAfterPlayer, 5);

assert.deepEqual([...state().adVideos], ['v'], 'video with ads remembered');
JSON.parse('{"adPlacements":[],"playerAds":[],"adBreakHeartbeatParams":"x","videoDetails":{"videoId":"clean"}}');
assert.deepEqual([...state().adVideos], ['v'], 'empty ad lists are not ads');
window.__onlymusicAds.pruned = prunedAfterPlayer;
window.__onlymusicAds.blocked = blockedAfterPlayer;

// 2. JSON.parse prunes feed ads recursively, keeps real content
const feed = JSON.parse(JSON.stringify({
  contents: [
    { richItemRenderer: { content: { adSlotRenderer: { ad: 1 } } } },
    { richItemRenderer: { content: { videoRenderer: { videoId: 'keep1' } } } },
    { reelShelfRenderer: { items: [{ adSlotRenderer: {}, reelItemRenderer: { videoId: 'keep2' } }] } },
  ],
  onResponseReceivedActions: [{ appendContinuationItemsAction: { continuationItems: [{ adSlotRenderer: {} }, { videoRenderer: { videoId: 'keep3' } }] } }],
}));
assert.equal(feed.contents[0].richItemRenderer.content.adSlotRenderer, undefined);
assert.ok(feed.contents[0].richItemRenderer.content); // wrapper object preserved
assert.equal(feed.contents[1].richItemRenderer.content.videoRenderer.videoId, 'keep1');
assert.equal(feed.contents[2].reelShelfRenderer.items[0].adSlotRenderer, undefined);
assert.equal(feed.contents[2].reelShelfRenderer.items[0].reelItemRenderer.videoId, 'keep2');
assert.equal(feed.onResponseReceivedActions[0].appendContinuationItemsAction.continuationItems[0].adSlotRenderer, undefined);
assert.equal(feed.onResponseReceivedActions[0].appendContinuationItemsAction.continuationItems[1].videoRenderer.videoId, 'keep3');
assert.equal(state().pruned, prunedAfterPlayer + 1, 'feed response counted');
assert.equal(state().blocked, blockedAfterPlayer + 3);

// 3. JSON without ad markers is returned untouched and not counted
const before = { pruned: state().pruned, blocked: state().blocked };
const plain = JSON.parse('{"a":1,"b":[2,3],"c":{"d":"adPlacements"}}');
assert.deepEqual(plain, { a: 1, b: [2, 3], c: { d: 'adPlacements' } });
assert.equal(state().pruned, before.pruned);
assert.equal(state().blocked, before.blocked);
assert.equal(JSON.parse('42'), 42);
assert.equal(JSON.parse('"adPlacements"'), 'adPlacements');

// 4. ytInitialPlayerResponse setter prunes
window.ytInitialPlayerResponse = { playerAds: [1], adPlacements: [2], videoDetails: { videoId: 'init' } };
assert.equal(window.ytInitialPlayerResponse.playerAds, undefined);
assert.equal(window.ytInitialPlayerResponse.adPlacements, undefined);
assert.equal(window.ytInitialPlayerResponse.videoDetails.videoId, 'init');

// 5. ytInitialData setter prunes feed renderers
window.ytInitialData = { contents: [{ adSlotRenderer: {} }, { videoRenderer: { videoId: 'x' } }] };
assert.equal(window.ytInitialData.contents[0].adSlotRenderer, undefined);
assert.equal(window.ytInitialData.contents[1].videoRenderer.videoId, 'x');

// 6. fetch hook prunes endpoint responses and preserves metadata
const res = await window.fetch('https://www.youtube.com/youtubei/v1/player?key=k');
const body = await res.json();
assert.equal(body.adPlacements, undefined);
assert.equal(body.playerAds, undefined);
assert.equal(body.auxiliaryUi.messageRenderers.upsellDialogRenderer, undefined);
assert.equal(body.videoDetails.videoId, 'abc123');
assert.equal(res.url, 'https://www.youtube.com/youtubei/v1/player?key=k');
assert.equal(res.headers.get('content-length'), null);
assert.equal(res.headers.get('content-type'), 'application/json; charset=utf-8');

// 7. fetch hook leaves non-endpoint responses alone
const other = await window.fetch('https://www.youtube.com/youtubei/v1/untouched');
assert.equal(other, untouched, 'non-endpoint response passed through untouched');

// 8. stats messages are posted and carry counters
await new Promise((r) => setTimeout(r, 1400));
const stats = messages.filter((m) => m.type === 'stats');
assert.ok(stats.length >= 1, 'stats posted');
const last = stats[stats.length - 1];
assert.ok(last.pruned >= 4 && last.blocked >= 11 && last.ssai === true, JSON.stringify(last));

// 9. confirm dialogs: only the idle check is answered, never by falling back to some button
const button = (text) => ({ textContent: text, clicks: 0, getAttribute() { return null; }, click() { this.clicks += 1; } });
let removed = 0;
const confirmDialog = (text, buttons) => ({
  textContent: text,
  querySelectorAll() { return buttons; },
  closest() { return null; },
  remove() { removed += 1; },
});
const destructive = [button('Cancel'), button('Delete')];
const idleWithoutYes = [button('No'), button('Stop')];
const idle = [button('No'), button('Yes')];
const dialogs = [
  confirmDialog('Delete playlist?', destructive),
  confirmDialog('Video paused. Continue watching?', idleWithoutYes),
  confirmDialog('Video paused. Continue watching?', idle),
];
globalThis.document.querySelectorAll = (sel) => (sel.includes('confirm-dialog') ? dialogs : []);
function sweepOn(hostname) {
  const listeners = {};
  globalThis.document.addEventListener = (type, fn) => { listeners[type] = fn; };
  globalThis.location = { hostname };
  delete window.__onlymusicAds;
  vm.runInThisContext(code, { filename: 'adblock.js' });
  return new Promise((r) => setTimeout(r, 500));
}
await sweepOn('music.youtube.com');
assert.equal(idle[1].clicks, 0, 'idle prompts on YouTube Music belong to music.js');
await sweepOn('m.youtube.com');
assert.equal(idle[1].clicks, 1, 'idle prompt continued');
assert.ok([...destructive, ...idleWithoutYes, idle[0]].every((b) => b.clicks === 0), 'no fallback clicks');
assert.equal(removed, 0, 'no dialog removed');

// 10. idempotent: running again is a no-op
const installedCount = messages.filter((m) => m.type === 'scriptInstalled').length;
vm.runInThisContext(code, { filename: 'adblock.js' });
assert.equal(messages.filter((m) => m.type === 'scriptInstalled').length, installedCount);

console.log('adblock.js harness: all checks passed');
console.log('final stats:', JSON.stringify(last));
