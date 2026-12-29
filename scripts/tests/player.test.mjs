// Node harness for Onlymusic/Scripts/player.js (docs/USERSCRIPTS.md §5). Fake clock, made-up songs in
// the shapes YouTube Music's page had on 2026-12-27.
// Run: node scripts/tests/player.test.mjs Onlymusic/Scripts/player.js
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const code = fs.readFileSync(process.argv[2], 'utf8');
const runs = (...parts) => ({ runs: parts.map((text) => ({ text })) });

const menuItems = (id) => [
  { menuNavigationItemRenderer: { text: runs('Start mix'), icon: { iconType: 'MIX' }, navigationEndpoint: { secret: 1 } } },
  { menuServiceItemRenderer: { text: runs('Play next'), icon: { iconType: 'QUEUE_PLAY_NEXT' }, serviceEndpoint: {} } },
  { toggleMenuServiceItemRenderer: { defaultText: runs('Save to library'), toggledText: runs('Remove from library'),
    defaultIcon: { iconType: 'BOOKMARK_BORDER' }, defaultServiceEndpoint: { feedbackEndpoint: { feedbackToken: `lib-${id}` } } } },
  { toggleMenuServiceItemRenderer: { defaultText: runs('Add to liked songs'), toggledText: runs('Remove from liked songs'),
    defaultIcon: { iconType: 'FAVORITE' }, defaultServiceEndpoint: { likeEndpoint: {} } } },
  { menuServiceItemDownloadRenderer: { serviceEndpoint: {} } },
  { menuServiceItemRenderer: { text: runs('Remove from playlist'), icon: { iconType: 'REMOVE_FROM_PLAYLIST' },
    serviceEndpoint: { playlistEditEndpoint: { playlistId: 'RDmix' } } } },
];
const song = (id, type = 'MUSIC_VIDEO_TYPE_ATV') => ({ playlistPanelVideoRenderer: {
  videoId: id, title: runs('Song ', id), shortBylineText: runs('Artist'), longBylineText: runs('Artist', ' • ', 'Album'),
  lengthText: runs('3:34'), thumbnail: { thumbnails: [{ url: 'small' }, { url: `large-${id}` }] },
  navigationEndpoint: { watchEndpoint: { watchEndpointMusicSupportedConfigs: { watchEndpointMusicConfig: { musicVideoType: type } } } },
  menu: { menuRenderer: { items: menuItems(id) } },
} });
const inner = (entry) => entry.playlistPanelVideoRenderer || entry.playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer;

function makePage({ host = 'music.youtube.com', top = true } = {}) {
  const page = { messages: [], pressed: [], rows: [], now: 0, head: [], timers: [], subscribers: [], requests: [] };
  const chip = (title, isSelected) => ({ chipCloudChipRenderer: { text: runs(title), isSelected } });
  page.state = {
    queue: {
      items: [song('one'), song('two', 'MUSIC_VIDEO_TYPE_OMV'), { playlistPanelVideoWrapperRenderer: { primaryRenderer: song('three') } }],
      automixItems: [song('auto'), song('one')],
      selectedItemIndex: 1, autoplay: true, shuffleEnabled: false, repeatMode: 'NONE',
      header: { subtitle: runs('Test Mix'), buttons: [chip('Save', false)] },
      steeringChips: { chips: [chip('All', true), chip('Party', false)] },
    },
    likeStatus: { videos: {} },
    toggleStates: { feedbackToggleStates: {} },
    playerPage: {
      playerOverlay: { playerOverlayRenderer: { actions: [{ likeButtonRenderer: { target: { videoId: 'two' }, likeStatus: 'DISLIKE' } }] } },
      playerPageTabs: [
        { tabRenderer: { title: 'Up next', content: { musicQueueRenderer: {} } } },
        { tabRenderer: { title: 'Lyrics', endpoint: { browseEndpoint: { browseId: 'LYRICS1',
          browseEndpointContextSupportedConfigs: { browseEndpointContextMusicConfig: { pageType: 'MUSIC_PAGE_TYPE_TRACK_LYRICS' } } } } } },
        { tabRenderer: { title: 'Comments', content: { sectionListRenderer: { continuations: [{ reloadContinuationData: { continuation: 'COMMENTS1' } }] } } } },
      ],
    },
  };
  const store = {
    subscribe(fn) { page.subscribers.push(fn); },
    dispatch(action) {
      page.pressed.push(`${action.type}:${action.payload}`);
      if (action.type === 'SET_INDEX') { page.state.queue.selectedItemIndex = action.payload; }
    },
  };
  const click = (name) => ({ click() { page.pressed.push(name); } });
  const element = (name, data, extra = {}) => ({ ...click(name), polymerController: { data }, querySelector() { return null; }, ...extra });
  page.attributes = { page: new Set(['player-page-open']), layout: new Set(['player-visible']) };
  const app = { getState: () => page.state, polymerController: { store: { store } }, appendChild(host_) { page.rows.push(host_); } };
  page.single = {
    'ytmusic-app': app,
    'ytmusic-app-layout': { hasAttribute: (name) => page.attributes.layout.has(name) },
    'ytmusic-app-layout > ytmusic-player-bar': { getBoundingClientRect: () => ({ x: 0, y: 714, width: 402, height: 64 }) },
    'ytmusic-player-page': { hasAttribute: (name) => page.attributes.page.has(name),
      polymerController: { onCollapseButtonClick() { page.pressed.push('collapse'); } } },
    'ytmusic-player-page #automix': click('autoplay'),
    'ytmusic-player-controls': { polymerController: {
      onShuffleButtonClick() { page.pressed.push('shuffle'); }, onRepeatButtonClick() { page.pressed.push('repeat'); } } },
    // As the page does: the current place in the queue isn't changed.
    'ytmusic-player-queue': { polymerController: { onDrop(event) {
      const { data, parentElement } = event.detail.dragEl;
      const items = page.state.queue.items;
      const from = items.findIndex((item) => item.playlistPanelVideoRenderer === data || item.playlistPanelVideoWrapperRenderer === data);
      const [moved] = items.splice(from, 1);
      items.splice(parentElement.children.indexOf(event.detail.dragEl), 0, moved);
    } } },
  };
  const many = (selector) => {
    const queue = page.state.queue;
    if (selector === 'ytmusic-player-queue-item') {
      return [...queue.items, ...queue.automixItems].map((entry) => element('row', inner(entry),
        { querySelector: () => click(`play ${inner(entry).videoId}`) }));
    }
    if (selector === 'ytmusic-chip-cloud-chip-renderer') {
      return [...queue.steeringChips.chips, ...queue.header.buttons].map((item) =>
        element(`chip ${item.chipCloudChipRenderer.text.runs[0].text}`, item.chipCloudChipRenderer));
    }
    if (selector === 'ytmusic-like-button-renderer') {
      return ['other', 'two'].map((id) => ({ polymerController: { data: { target: { videoId: id } },
        onLikeTap() { page.pressed.push(`like ${id}`); }, onDislikeTap() { page.pressed.push(`dislike ${id}`); } } }));
    }
    return [];
  };
  const add = (fn, delay, every) => { page.timers.push({ id: page.timers.length + 1, fn, at: page.now + delay, every }); return page.timers.length; };
  const clear = (id) => { page.timers.forEach((timer) => { if (timer.id === id) { timer.done = true; } }); };
  page.wait = (ms) => {
    const end = page.now + ms;
    for (;;) {
      const next = page.timers.filter((timer) => !timer.done && timer.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) { break; }
      page.now = next.at;
      if (next.every) { next.at += next.every; } else { next.done = true; }
      next.fn();
    }
    page.now = end;
  };
  const window = {
    webkit: { messageHandlers: { onlymusic: { postMessage: (message) => page.messages.push(message) } } },
    atob,
    ytcfg: { get: (name) => ({ LOGGED_IN: true, INNERTUBE_CONTEXT: { client: {} } })[name] },
    addEventListener() {},
  };
  window.top = top ? window : {};
  // As in a browser: an address, a state, and going back.
  const start = `https://${host}/`;
  page.entries = [{ url: start, state: null }];
  page.place = 0;
  const location = { hostname: host, get href() { return page.entries[page.place].url; }, get pathname() { return new URL(location.href).pathname; } };
  window.history = {
    get state() { return page.entries[page.place].state; },
    pushState(state, title, url) {
      const entry = { url: new URL(url, location.href).href, state };
      page.entries.splice(++page.place, Infinity, entry);
    },
    replaceState(state, title, url) { page.entries[page.place] = { url: new URL(url, location.href).href, state }; },
  };
  page.paths = () => page.entries.map((entry) => entry.url.slice(start.length) + (entry.state ? `:${entry.state}` : ''));
  page.play = (state, metadata = {}) => {
    window.__onlymusic = { getState: () => state, nowPlaying: () => JSON.stringify(metadata) };
  };
  window.MutationObserver = class {
    constructor(changed) { page.attributesChanged = changed; }
    observe(element, options) { page.watched = options.attributeFilter; }
  };
  page.answers = {};
  vm.runInNewContext(code, {
    window, location, URL,
    document: {
      querySelector: (selector) => page.single[selector] || null,
      querySelectorAll: many,
      getElementById: () => page.head.find((style) => !style.removed) || null,
      head: { appendChild(style) { page.head.push(style); } },
      createElement: (name) => {
        const made = { name, style: {}, children: [], setAttribute() {}, appendChild(child) { made.children.push(child); },
          querySelector: () => null, click() { page.pressed.push(`${name}:${(made.data.text || made.data.defaultText).runs[0].text}`); },
          remove() { made.removed = true; } };
        return made;
      },
    },
    setTimeout: (fn, delay) => add(fn, delay), setInterval: (fn, delay) => add(fn, delay, delay), clearInterval: clear,
    fetch: async (url, options) => {
      const name = /v1\/(\w+)/.exec(url)[1];
      page.requests.push([name, JSON.parse(options.body)]);
      const answer = page.answers[name];
      return { ok: !!answer, status: answer ? 200 : 500, json: async () => answer };
    },
  }, { filename: 'player.js' });
  page.window = window;
  page.api = window.__onlymusicPlayer;
  page.snapshot = () => JSON.parse(page.api.snapshot());
  page.take = () => page.pressed.splice(0);
  page.posted = () => page.messages.filter((message) => message.type === 'playerSnapshot');
  return page;
}

// Snapshot
let page = makePage();
let s = page.snapshot();
assert.equal(s.ready, true);
assert.deepEqual(s.items.map((item) => item.key), ['q0:one', 'q1:two', 'q2:three'], 'a song wrapped with its video is read too');
assert.deepEqual(s.upcoming.map((item) => item.key), ['a0:auto', 'a1:one']);
assert.deepEqual(s.items[0], { key: 'q0:one', videoId: 'one', title: 'Song one', artist: 'Artist', subtitle: 'Artist • Album',
  length: '3:34', artwork: 'large-one', hasVideo: false });
assert.deepEqual(s.items.map((item) => item.hasVideo), [false, true, true]);
assert.equal(s.currentKey, 'q1:two');
assert.equal(s.context, 'Test Mix');
assert.deepEqual(s.chips, [{ title: 'All', selected: true }, { title: 'Party', selected: false }]);
assert.equal(s.like, 'DISLIKE', 'like status from the page when nothing newer is known');
page.state.likeStatus.videos.two = 'LIKE';
assert.equal(page.snapshot().like, 'LIKE', 'a newer like status wins');
assert.deepEqual([s.hasLyrics, s.hasComments, s.playerOpen, s.playerVisible, s.signedIn], [true, true, true, true, true]);
assert.deepEqual(s.bar, { x: 0, y: 714, width: 402, height: 64 });
assert.ok(!page.api.snapshot().includes('secret') && !page.api.snapshot().includes('lib-'), "the page's own data stays in the page");

// Parts of the page missing
page.single['ytmusic-app-layout > ytmusic-player-bar'] = null;
page.state.playerPage = undefined;
page.state.queue.header = page.state.queue.steeringChips = page.state.queue.automixItems = undefined;
s = page.snapshot();
assert.deepEqual([s.ready, s.bar, s.context, s.chips.length, s.upcoming.length, s.hasLyrics], [true, null, '', 0, 0, false], 'optional parts may be missing');
page.state.queue.selectedItemIndex = 9;
assert.deepEqual([page.snapshot().currentKey, page.snapshot().loaded], ['', null], 'nothing playing');
page.state.queue = undefined;
assert.equal(page.snapshot().ready, false, 'no queue: not ready');
page.state = { get queue() { throw new TypeError('changed'); } };
assert.equal(page.snapshot().ready, false, 'a changed page never throws');
page.snapshot();
assert.equal(page.messages.filter((m) => m.type === 'log').length, 1, 'the same problem is logged once');
assert.equal(page.api.toggleShuffle(), true);
assert.equal(page.api.play('q0:one'), false, 'an action on a changed page answers false');

// A song picked in the page: it fills a new queue but keeps the old position until the song after it
// (seen in the page, 2026-12-28). Its rows and its player know better.
{
  const picked = makePage();
  const queue = picked.state.queue;
  const select = (place) => queue.items.forEach((entry, index) => { inner(entry).selected = index === place; });
  const now = () => { const seen = picked.snapshot(); return [seen.currentKey, seen.loaded && seen.loaded.videoId, seen.playerVisible]; };
  queue.selectedItemIndex = 9;
  select(0);
  assert.deepEqual(now(), ['q0:one', null, true], 'the marked row, not a position outside the queue');
  queue.selectedItemIndex = 2;
  assert.deepEqual(now(), ['q0:one', null, true], 'the marked row, not another song at the old position');
  picked.api.move('q0:one', 2);
  assert.deepEqual(picked.take(), [], 'moving it leaves the position right by chance');
  assert.equal(picked.snapshot().currentKey, 'q2:one');
  select(1);
  picked.api.like();
  assert.deepEqual(picked.take(), [], 'likes the marked song: it has no button here');

  select(-1);
  queue.selectedItemIndex = 9;
  picked.play({ videoId: 'two', title: 'Song two', artist: 'Artist' });
  assert.equal(picked.snapshot().currentKey, `q${queue.items.map((entry) => inner(entry).videoId).indexOf('two')}:two`, "no mark: the loaded song's row");

  queue.items = [];
  picked.play({ videoId: 'new', title: 'New song', artist: 'Someone' }, { title: 'New song', artwork: 'cover' });
  assert.deepEqual(picked.snapshot().loaded, { key: 'p0:new', videoId: 'new', title: 'New song', artist: 'Someone', subtitle: 'Someone',
    length: '', artwork: 'cover', hasVideo: false }, 'no row yet: what the player has loaded');
  assert.equal(picked.snapshot().currentKey, 'p0:new');
  picked.play({ videoId: 'new', title: 'New song', artist: 'Someone' }, { title: 'Old song', artwork: 'old cover' });
  assert.equal(picked.snapshot().loaded.artwork, '', "not the last song's cover");
  assert.equal(picked.api.menu('p0:new'), '[]', 'it has no menu');

  picked.attributes.layout.clear();
  assert.equal(picked.snapshot().playerVisible, true, "the page's open player counts as visible");
  picked.attributes.page.clear();
  assert.equal(picked.snapshot().playerVisible, false);
  picked.play({ videoId: 'new', title: 'New song', artist: 'Someone', started: true });
  assert.equal(picked.snapshot().playerVisible, true, 'so does one with a song playing or paused');
}

// The page's player stays out of the history: going back leads to the page before, not to the player
{
  const visit = (view, state, url) => view.window.history.pushState(state, '', url);
  const view = makePage();
  visit(view, 'list', 'search?q=x');
  visit(view, 'one', 'watch?v=one');
  assert.deepEqual(view.paths(), ['', 'watch?v=one:one'], 'an open player takes the place of the page under it');
  visit(view, 'two', 'watch?v=two');
  view.window.history.replaceState('two!', '', 'watch?v=two');
  visit(view, 'new', 'search?q=x');
  assert.deepEqual(view.paths(), ['', 'search?q=x:list'], 'closed: the page is back, with what it knew');
  visit(view, 'explore', 'explore');
  assert.deepEqual(view.paths(), ['', 'search?q=x:list', 'explore:explore']);

  visit(view, 'one', 'watch?v=one');
  visit(view, 'album', 'browse/album');
  assert.deepEqual(view.paths(), ['', 'search?q=x:list', 'explore:explore', 'browse/album:album'], 'to another page from the open player');

  const linked = makePage();
  linked.entries[0].url += 'watch?v=one';
  visit(linked, 'home', '/');
  assert.deepEqual(linked.paths(), [':home'], 'the app started with a song');

  const unreadable = makePage();
  unreadable.state = null;
  visit(unreadable, 'one', 'watch?v=one');
  assert.deepEqual(unreadable.paths(), ['', 'watch?v=one:one'], "with the web player the page's own history stays");
}

// Reporting
page = makePage();
page.wait(1000);
assert.equal(page.subscribers.length, 1, 'connects once');
assert.equal(page.posted().length, 1, 'posts the first snapshot');
page.subscribers[0](); page.subscribers[0]();
page.wait(200);
assert.equal(page.posted().length, 1, 'no change, no message');
page.state.queue.shuffleEnabled = true;
page.subscribers[0](); page.subscribers[0]();
page.wait(200);
assert.equal(page.posted().length, 2, 'one message for several changes in a row');
assert.equal(JSON.parse(page.posted()[1].snapshot).shuffle, true);
page.attributes.layout.clear();
page.attributes.page.clear();
page.attributesChanged();
page.wait(200);
assert.equal(JSON.parse(page.posted()[2].snapshot).playerVisible, false, 'the page hides its player without changing its store');
assert.deepEqual([...page.watched], ['player-visible', 'player-page-open']);

// Actions
for (const [name, pressed] of [['toggleShuffle', 'shuffle'], ['cycleRepeat', 'repeat'], ['toggleAutoplay', 'autoplay'],
  ['closePlayer', 'collapse'], ['saveQueue', 'chip Save'], ['like', 'like two'], ['dislike', 'dislike two']]) {
  assert.equal(page.api[name](), true, name);
  assert.deepEqual(page.take(), [pressed], name);
}
assert.equal(page.api.selectChip(1), true);
assert.equal(page.api.selectChip(7), false, 'no such chip');
assert.deepEqual(page.take(), ['chip Party']);
assert.equal(page.api.play('a0:auto'), true);
assert.equal(page.api.play('q0:three'), true, 'found again after the queue moved');
assert.equal(page.api.play('q0:gone'), false);
assert.equal(page.api.play('nonsense'), false);
assert.deepEqual(page.take(), ['play auto', 'play three']);
page.single['ytmusic-player-controls'] = null;
assert.equal(page.api.toggleShuffle(), false, 'missing controls');

// The page's own player is hidden once, and comes back
const hidden = () => page.head.filter((style) => !style.removed).length;
assert.equal(page.api.showNative(true) && page.api.showNative(true), true);
assert.equal(hidden(), 1);
assert.match(page.head[0].textContent, /ytmusic-player-page/);
page.api.showNative(false);
page.api.showNative(false);
assert.equal(hidden(), 0);

// Reordering keeps the current song current
const order = () => page.state.queue.items.map((item) => inner(item).videoId).join(' ');
assert.equal(page.api.move('q0:one', 2), true);
assert.deepEqual([order(), page.snapshot().currentKey, page.take()], ['two three one', 'q0:two', ['SET_INDEX:0']]);
assert.equal(page.api.move('q1:three', 0), true, 'a song wrapped with its video');
assert.deepEqual([order(), page.snapshot().currentKey], ['three two one', 'q1:two']);
page.take();
assert.equal(page.api.move('q0:three', 0), true);
assert.equal(page.api.move('q0:three', 3), false, 'outside the queue');
assert.equal(page.api.move('a0:auto', 0), false, 'autoplay songs have no place in the queue');
assert.deepEqual(page.take(), []);

// Menu
const menu = (key) => JSON.parse(page.api.menu(key));
assert.deepEqual(menu('q2:one'), [
  { id: '0:MIX', title: 'Start mix', icon: 'MIX', on: false },
  { id: '1:QUEUE_PLAY_NEXT', title: 'Play next', icon: 'QUEUE_PLAY_NEXT', on: false },
  { id: '2:BOOKMARK_BORDER', title: 'Save to library', icon: 'BOOKMARK_BORDER', on: false },
  { id: '3:FAVORITE', title: 'Add to liked songs', icon: 'FAVORITE', on: false },
], 'no download, and no editing of a mix');
page.state.toggleStates.feedbackToggleStates['lib-one'] = true;
page.state.likeStatus.videos.one = 'LIKE';
assert.deepEqual(menu('q2:one').slice(2).map((item) => [item.title, item.on]),
  [['Remove from library', true], ['Remove from liked songs', true]], 'toggles show their state');
assert.deepEqual(menu('q9:gone'), []);
for (const item of menu('q2:one')) {
  assert.equal(page.api.runMenu('q2:one', item.id), true);
  page.wait(100);
}
assert.deepEqual(page.take(), ['ytmusic-menu-navigation-item-renderer:Start mix', 'ytmusic-menu-service-item-renderer:Play next',
  'ytmusic-toggle-menu-service-item-renderer:Save to library', 'ytmusic-toggle-menu-service-item-renderer:Add to liked songs']);
assert.ok(page.rows.every((row) => !row.removed), 'rows stay to hear the answer');
page.wait(9000);
assert.ok(page.rows.length === 4 && page.rows.every((row) => row.removed), 'and are removed afterwards');
// Removing a song before the one that plays keeps the page on the one that plays
{
  const removal = makePage();
  const items = removal.state.queue.items;
  inner(items[0]).menu.menuRenderer.items.push({ menuServiceItemRenderer: { text: runs('Remove from queue'), icon: { iconType: 'REMOVE' } } });
  const row = JSON.parse(removal.api.menu('q0:one')).find((item) => item.icon === 'REMOVE');
  assert.equal(removal.api.runMenu('q0:one', row.id), true);
  removal.wait(100);
  removal.state.queue.items = items.slice(1);
  removal.wait(100);
  assert.equal(removal.snapshot().currentKey, 'q0:two');
  // A removal the page doesn't do changes nothing
  const refused = makePage();
  inner(refused.state.queue.items[0]).menu.menuRenderer.items.push({ menuServiceItemRenderer: { text: runs('Remove'), icon: { iconType: 'REMOVE' } } });
  refused.api.runMenu('q0:one', JSON.parse(refused.api.menu('q0:one')).find((item) => item.icon === 'REMOVE').id);
  refused.wait(10000);
  assert.equal(refused.snapshot().currentKey, 'q1:two');
  assert.ok(!refused.pressed.some((entry) => entry.startsWith('SET_INDEX')));
}
assert.equal(page.api.runMenu('q2:one', '1:ALBUM'), false, 'a row that has changed is not run');

// Lyrics and comments
assert.equal(await page.api.lyrics(), '', 'a failure answers nothing');
page.answers.browse = { contents: { sectionListRenderer: { contents: [
  { musicDescriptionShelfRenderer: { description: runs('la la'), footer: runs('Source: X') } }] } } };
assert.deepEqual(JSON.parse(await page.api.lyrics()), { videoId: 'two', text: 'la la', source: 'Source: X' }, 'asked again after a failure');
await page.api.lyrics();
assert.equal(page.requests.length, 2, 'the answer is kept');
const thread = (key) => ({ commentThreadRenderer: { commentViewModel: { commentViewModel: { commentKey: key } } } });
page.answers.next = {
  onResponseReceivedEndpoints: [
    { reloadContinuationItemsCommand: { continuationItems: [{ commentsHeaderRenderer: { countText: runs('8,155', ' Comments') } }] } },
    { reloadContinuationItemsCommand: { continuationItems: [thread('k2'), thread('k1'), { continuationItemRenderer: {} }] } }],
  frameworkUpdates: { entityBatchUpdate: { mutations: [{ payload: {} }, ...['k1', 'k2'].map((key) => ({ payload: { commentEntityPayload: { key,
    properties: { commentId: `id-${key}`, content: { content: `text ${key}` }, publishedTime: '1 day ago' },
    author: { displayName: '@someone', avatarThumbnailUrl: 'face' }, toolbar: { likeCountNotliked: ' 80 ' } } } }))] } },
};
const comments = JSON.parse(await page.api.comments());
assert.deepEqual([comments.count, comments.comments.map((comment) => comment.id)], [8155, ['id-k2', 'id-k1']], "count, and the page's order");
assert.deepEqual(comments.comments[0], { id: 'id-k2', author: '@someone', avatar: 'face', text: 'text k2', time: '1 day ago', likes: '80' });
// Just after a song change the tabs are still the last song's: wait for them, and give up in the end
{
  const late = makePage();
  const next = late.state.playerPage.playerPageTabs[2].tabRenderer.content.sectionListRenderer.continuations[0].reloadContinuationData;
  const tokenOf = (id) => encodeURIComponent(btoa(`\x12\x0b${id}\x18`));
  next.continuation = tokenOf('one');
  late.answers.next = page.answers.next;
  const flush = async () => { for (let i = 0; i < 20; i++) { await null; } };
  const waiting = late.api.comments();
  late.wait(600);
  await flush();
  assert.equal(late.requests.length, 0, 'nothing is asked with the last song\'s token');
  next.continuation = tokenOf('two');
  late.wait(200);
  assert.equal(JSON.parse(await waiting).videoId, 'two');
  assert.equal(late.requests.length, 1);
  next.continuation = tokenOf('three');
  const never = late.api.lyrics();
  late.wait(6000);
  assert.equal(await never, '');
}

page.state.playerPage.playerPageTabs[1].tabRenderer.unselectable = true;
assert.equal(page.snapshot().hasLyrics, false, 'a disabled lyrics tab');
assert.equal(await page.api.lyrics(), '');

// Native plays another song than the page has: the page isn't moved, and answers for native's song
{
  const away = makePage();
  const flush = async () => { for (let i = 0; i < 20; i++) { await null; } };
  const answerFor = (id) => ({
    contents: { singleColumnMusicWatchNextResultsRenderer: { tabbedRenderer: { watchNextTabbedResultsRenderer: { tabs: [
      { tabRenderer: { title: 'Lyrics', endpoint: { browseEndpoint: { browseId: `LYRICS-${id}`,
        browseEndpointContextSupportedConfigs: { browseEndpointContextMusicConfig: { pageType: 'MUSIC_PAGE_TYPE_TRACK_LYRICS' } } } } } },
    ] } } } },
    playerOverlays: { playerOverlayRenderer: { actions: [{ likeButtonRenderer: { target: { videoId: id }, likeStatus: 'INDIFFERENT' } }] } },
  });
  away.answers.next = answerFor('three');
  away.answers.browse = { contents: { sectionListRenderer: { contents: [{ musicDescriptionShelfRenderer: { description: runs('mm') } }] } } };
  away.state.queue.items.forEach((entry) => { inner(entry).selected = inner(entry).videoId === 'two'; });

  assert.equal(away.api.like('three'), false, "the page's like button is another song's");
  assert.equal(away.api.follow('three'), true);
  let seen = away.snapshot();
  assert.deepEqual([seen.currentKey, seen.about, seen.like, seen.hasLyrics, seen.hasComments], ['q1:two', 'three', 'INDIFFERENT', false, false],
    'nothing of the old song while the new one loads');
  assert.equal(away.api.like('three'), false, 'no like button yet');
  await flush();
  seen = away.snapshot();
  assert.deepEqual([seen.about, seen.hasLyrics, seen.hasComments], ['three', true, false]);
  away.api.follow('three');
  assert.equal(away.requests.length, 1, 'asked once');
  assert.deepEqual(JSON.parse(await away.api.lyrics()), { videoId: 'three', text: 'mm', source: '' });
  assert.equal(away.requests[1][1].browseId, 'LYRICS-three');

  assert.equal(away.api.like('two'), false, 'never the song the page has');
  assert.equal(away.api.like('three'), true);
  const [made] = away.rows[0].children;
  made.onLikeTap = () => away.pressed.push(`like ${made.data.target.videoId}`);
  away.wait(100);
  assert.deepEqual(away.take(), ['like three']);
  away.state.likeStatus.videos.three = 'LIKE';
  assert.equal(away.snapshot().like, 'LIKE');
  away.answers.next = answerFor('other');
  away.api.follow('one');
  await flush();
  assert.equal(away.api.dislike('one'), false, "an answer with another song's button is not used");

  // Queue changes leave the page's player alone
  away.api.move('q2:three', 0);
  assert.deepEqual(away.take(), [], 'no SET_INDEX: it would play');
  inner(away.state.queue.items[2]).menu.menuRenderer.items.push({ menuServiceItemRenderer: { text: runs('Remove'), icon: { iconType: 'REMOVE' } } });
  assert.ok(!away.api.menu('q2:two').includes('REMOVE"'), "the page's own song can't be removed under native");
  away.api.follow('');
  assert.deepEqual([away.snapshot().about, away.snapshot().like], ['two', 'DISLIKE'], 'the page is right again');
  away.api.follow('three');
  away.api.follow('two');
  assert.equal(away.snapshot().about, 'two', "so it is for the page's own song");
  away.answers.next = null;
  away.api.follow('gone');
  await flush();
  assert.deepEqual([away.snapshot().hasLyrics, away.api.like('gone'), await away.api.lyrics()], [false, false, ''], 'a failed request');
}

// Elsewhere the script only announces itself.
for (const other of [makePage({ host: 'example.com' }), makePage({ top: false })]) {
  assert.equal(typeof other.api.snapshot, 'undefined');
  assert.deepEqual(other.messages.map((message) => message.type), ['scriptInstalled']);
}

console.log('player.js harness: all checks passed');
