// Onlymusic — player.js
// Injection: document start, top frame, page world.
// Spec: docs/USERSCRIPTS.md §5.
//
// What the native player screen needs from YouTube Music's page:
//   1. snapshot(): the queue, the current song and the player's settings, posted when they change.
//   2. Actions, asked for by name: the page's own data for them (endpoints, tokens) stays here.
//   3. lyrics() and comments(), loaded when asked for.
//   4. follow(): like, lyrics and comments for native's song while the page stays on another.
//
// It reads YouTube Music's internal store and presses the page's own controls. If any of that is
// missing the snapshot says `ready: false` and the app shows the web player instead.
(function () {
  'use strict';

  var VERSION = '0.5.0';
  var SCRIPT = 'player';

  function post(payload) {
    try {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.onlymusic) { handlers.onlymusic.postMessage(payload); }
    } catch (e) { /* bridge unavailable: never break the page */ }
  }

  function log(level, message) {
    post({ type: 'log', script: SCRIPT, level: level, message: String(message).slice(0, 500) });
  }

  if (window.__onlymusicPlayer) { return; }
  var api = window.__onlymusicPlayer = { version: VERSION };

  var active = false;
  try { active = window.top === window && location.hostname === 'music.youtube.com'; } catch (e) { active = false; }
  if (!active) {
    post({ type: 'scriptInstalled', script: SCRIPT, version: VERSION });
    return;
  }

  // ===========================================================================
  // Reading the page
  // ===========================================================================

  function find(selector) { return document.querySelector(selector); }
  function all(root, selector) { return Array.prototype.slice.call(root ? root.querySelectorAll(selector) : []); }
  /** Where a Polymer element keeps its methods and data. */
  function control(element) { return element && (element.polymerController || element); }
  function dataOf(element) { return (control(element) || {}).data || element.data; }

  function pageState() {
    var app = find('ytmusic-app');
    return app && typeof app.getState === 'function' ? app.getState() : null;
  }

  function store() {
    var app = find('ytmusic-app');
    var found = app && (control(app).store || app.store);
    found = found && found.store ? found.store : found;
    return found && typeof found.subscribe === 'function' ? found : null;
  }

  function text(value) {
    if (!value) { return ''; }
    if (value.simpleText) { return String(value.simpleText); }
    return (value.runs || []).map(function (run) { return run.text; }).join('');
  }

  /** A queue entry's song. A song that also has a video is wrapped together with it. */
  function songOf(entry) {
    var wrapper = entry && entry.playlistPanelVideoWrapperRenderer;
    var inner = wrapper ? wrapper.primaryRenderer : entry;
    return (inner && inner.playlistPanelVideoRenderer) || null;
  }

  function largest(thumbnails) {
    var list = (thumbnails && thumbnails.thumbnails) || [];
    return list.length ? String(list[list.length - 1].url || '') : '';
  }

  function musicType(song) {
    try {
      return String(song.navigationEndpoint.watchEndpoint.watchEndpointMusicSupportedConfigs
        .watchEndpointMusicConfig.musicVideoType || '');
    } catch (e) { return ''; }
  }

  /** `q` is the queue, `a` the songs autoplay adds after it. */
  function describe(section) {
    return function (entry, index) {
      var song = songOf(entry);
      if (!song || !song.videoId) { return null; }
      return {
        key: section + index + ':' + song.videoId,
        videoId: String(song.videoId),
        title: text(song.title),
        artist: text(song.shortBylineText),
        subtitle: text(song.longBylineText),
        length: text(song.lengthText),
        artwork: largest(song.thumbnail),
        hasVideo: !!entry.playlistPanelVideoWrapperRenderer || /_(OMV|UGC)$/.test(musicType(song))
      };
    };
  }

  function present(value) { return !!value; }

  function musicScript() { return window.__onlymusic || null; }

  /** What the page's player has loaded: `{ videoId, title, artist, started }`. */
  function loadedTrack() {
    try {
      var track = musicScript().getState();
      return track && track.videoId ? track : null;
    } catch (e) { return null; }
  }

  /**
   * The current song's place in the queue, or -1. For a song picked in the page `selectedItemIndex`
   * keeps its old value until the song after it, so the row the page has marked comes first.
   */
  function currentPlace(queue) {
    var songs = queue.items.map(songOf);
    var marked = songs.findIndex(function (song) { return !!song && song.selected === true; });
    if (marked >= 0) { return marked; }
    var track = loadedTrack();
    var there = songs[queue.selectedItemIndex];
    if (there && (!track || there.videoId === track.videoId)) { return queue.selectedItemIndex; }
    var loaded = track ? songs.findIndex(function (song) { return !!song && song.videoId === track.videoId; }) : -1;
    return loaded >= 0 || !there ? loaded : queue.selectedItemIndex;
  }

  /** The loaded track as a song, for the moment it has no row in the queue. */
  function songWithoutRow(track) {
    if (!track || !track.title) { return null; }
    var shown = {};
    try { shown = JSON.parse(musicScript().nowPlaying()); } catch (e) { /* without a cover */ }
    return {
      key: 'p0:' + track.videoId,
      videoId: String(track.videoId),
      title: String(track.title),
      artist: String(track.artist || ''),
      subtitle: String(track.artist || ''),
      length: '',
      // The page's media session can still be the last song's.
      artwork: shown.title === track.title ? String(shown.artwork || '') : '',
      hasVideo: false
    };
  }

  /** The song a key names, also after the queue has moved it. */
  function lookUp(key) {
    var match = /^([qa])(\d+):(.+)$/.exec(String(key));
    var state = pageState();
    if (!match || !state) { return null; }
    var own = match[1] === 'q' ? state.queue.items : state.queue.automixItems;
    var there = songOf((own || [])[Number(match[2])]);
    if (there && there.videoId === match[3]) { return there; }
    return (own || []).map(songOf).filter(function (song) { return song && song.videoId === match[3]; })[0] || null;
  }

  function likeStatus(state, videoId) {
    var known = ((state.likeStatus || {}).videos || {})[videoId];
    if (known) { return String(known); }
    try {
      var actions = state.playerPage.playerOverlay.playerOverlayRenderer.actions;
      for (var i = 0; i < actions.length; i++) {
        var like = actions[i].likeButtonRenderer;
        if (like && like.target.videoId === videoId) { return String(like.likeStatus); }
      }
    } catch (e) { /* no like button */ }
    return 'INDIFFERENT';
  }

  function tabs(state) {
    return ((state.playerPage || {}).playerPageTabs || []).map(function (tab) { return tab.tabRenderer || {}; });
  }

  // Native's song while it isn't the page's: `{ videoId, tabs, like }`, the last two once they are
  // loaded. The page itself isn't moved: that would start its player and interrupt native.
  var followed = null;

  /** The tabs of the song that is heard. */
  function songTabs(state) { return followed ? followed.tabs || [] : tabs(state); }

  function lyricsId(state) {
    var found = '';
    songTabs(state).forEach(function (tab) {
      try {
        var browse = tab.endpoint.browseEndpoint;
        var type = browse.browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig.pageType;
        if (type === 'MUSIC_PAGE_TYPE_TRACK_LYRICS' && !tab.unselectable) { found = String(browse.browseId || ''); }
      } catch (e) { /* another tab */ }
    });
    return found;
  }

  function commentsToken(state) {
    var found = '';
    songTabs(state).forEach(function (tab) {
      try {
        // Only the comments tab starts with a section list that is still to be loaded.
        var next = tab.content.sectionListRenderer.continuations[0];
        found = String((next.reloadContinuationData || next.nextContinuationData).continuation || '');
      } catch (e) { /* another tab */ }
    });
    return found;
  }

  function chipsOf(state) {
    return ((state.queue.steeringChips || {}).chips || []).map(function (chip) { return chip.chipCloudChipRenderer; })
      .filter(present);
  }

  /** The mini player bar. The full player holds a hidden one of its own. */
  function barFrame() {
    var bar = find('ytmusic-app-layout > ytmusic-player-bar');
    if (!bar) { return null; }
    var rect = bar.getBoundingClientRect();
    return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
  }

  function read() {
    var state = pageState();
    var queue = state && state.queue;
    if (!queue || !Array.isArray(queue.items)) { return { ready: false }; }
    var items = queue.items.map(describe('q'));
    var track = loadedTrack();
    var row = items[currentPlace(queue)] || null;
    var loaded = row ? null : songWithoutRow(track);
    var current = row || loaded;
    var layout = find('ytmusic-app-layout');
    var page = find('ytmusic-player-page');
    var open = !!(page && page.hasAttribute('player-page-open'));
    return {
      ready: true,
      signedIn: !!(window.ytcfg && window.ytcfg.get && window.ytcfg.get('LOGGED_IN')),
      currentKey: current ? current.key : '',
      loaded: loaded,
      // For the log: the page's own number, which can be wrong.
      position: Number(queue.selectedItemIndex),
      items: items.filter(present),
      upcoming: (queue.automixItems || []).map(describe('a')).filter(present),
      context: text((queue.header || {}).subtitle),
      autoplay: !!queue.autoplay,
      shuffle: !!queue.shuffleEnabled,
      repeat: String(queue.repeatMode || 'NONE'),
      chips: chipsOf(state).map(function (chip) { return { title: text(chip.text), selected: !!chip.isSelected }; }),
      about: followed ? followed.videoId : current ? current.videoId : '',
      like: followed ? followedLike(state) : current ? likeStatus(state, current.videoId) : 'INDIFFERENT',
      hasLyrics: !!lyricsId(state),
      hasComments: !!commentsToken(state),
      playerOpen: open,
      // The page can lose this mark with a song playing or paused, when songs are picked quickly.
      playerVisible: !!(layout && layout.hasAttribute('player-visible')) || !!(track && (open || track.started)),
      bar: barFrame()
    };
  }

  var failed = '';
  /** JSON for `PlayerSnapshot`. */
  api.snapshot = function () {
    try {
      return JSON.stringify(read());
    } catch (e) {
      var reason = (e && e.name) || 'error';
      if (reason !== failed) { failed = reason; log('warn', 'the page could not be read: ' + reason); }
      return '{"ready":false}';
    }
  };

  // ===========================================================================
  // Going back
  // ===========================================================================

  // The page adds its player to the history when it opens, and the page under it once more when it
  // closes. The native player closes it unseen, so going back would open it again, every time. While
  // the page's player is open it takes the place of the page under it instead, and gives it back.
  function keepPlayerOutOfHistory() {
    var history = window.history;
    var push = history.pushState.bind(history);
    var replace = history.replaceState.bind(history);
    var under = null;

    function isReadable() {
      try { return read().ready; } catch (e) { return false; }
    }
    function addressOf(url) { return new URL(String(url), location.href); }

    history.pushState = function (state, title, url) {
      var next = null;
      try { next = url === undefined || url === null ? null : addressOf(url); } catch (e) { /* the page's own error */ }
      var isOpen = location.pathname === '/watch';
      var opens = !!next && next.pathname === '/watch';
      if (!next || (!isOpen && !(opens && isReadable()))) { return push(state, title, url); }
      if (opens) {
        if (!isOpen) { under = { state: history.state, url: location.href }; }
        return replace(state, title, url);
      }
      var page = under;
      under = null;
      // The app was started with a song: there is no page to go back to.
      if (!page) { return replace(state, title, url); }
      replace(page.state, title, page.url);
      return next.href === page.url ? undefined : push(state, title, url);
    };
    window.addEventListener('popstate', function () { under = null; });
  }

  try { keepPlayerOutOfHistory(); } catch (e) { log('warn', 'history: ' + ((e && e.name) || 'error')); }

  // ===========================================================================
  // Actions
  // ===========================================================================

  /** Every action answers whether it could be done; a missing part of the page answers false. */
  function action(name, run) {
    api[name] = function () {
      try {
        if (run.apply(null, arguments)) { return true; }
        log('warn', name + ': not possible in this page');
      } catch (e) {
        log('warn', name + ' failed: ' + ((e && e.name) || 'error'));
      }
      return false;
    };
  }

  function press(element) {
    if (!element) { return false; }
    element.click();
    return true;
  }

  function call(element, method) {
    var target = control(element);
    if (!target || typeof target[method] !== 'function') { return false; }
    target[method]();
    return true;
  }

  // YouTube starts another song with it, whichever player has the sound.
  action('toggleShuffle', function () { return call(find('ytmusic-player-controls'), 'onShuffleButtonClick'); });
  action('cycleRepeat', function () { return call(find('ytmusic-player-controls'), 'onRepeatButtonClick'); });
  action('closePlayer', function () { return call(find('ytmusic-player-page'), 'onCollapseButtonClick'); });
  action('toggleAutoplay', function () { return press(find('ytmusic-player-page #automix')); });

  function followedLike(state) {
    var known = ((state.likeStatus || {}).videos || {})[followed.videoId];
    return String(known || (followed.like && followed.like.likeStatus) || 'INDIFFERENT');
  }

  /** A song the page isn't on has no button there: one is made from its own data, off screen. */
  function pressFollowedLike(method) {
    var data = followed.like;
    if (!data || !data.target || data.target.videoId !== followed.videoId) { return false; }
    var fresh = Object.assign({}, data, { likeStatus: followedLike(pageState()) });
    offScreen('ytmusic-like-button-renderer', fresh, function (element) { call(element, method); });
    return true;
  }

  /** Never rates another song than `videoId`. */
  function pressLike(method, videoId) {
    if (followed) { return followed.videoId === videoId && pressFollowedLike(method); }
    var state = pageState();
    var current = songOf(state.queue.items[currentPlace(state.queue)]);
    if (!current || (videoId && current.videoId !== videoId)) { return false; }
    var button = all(document, 'ytmusic-like-button-renderer').filter(function (element) {
      var data = dataOf(element);
      return !!(current && data && data.target && data.target.videoId === current.videoId);
    })[0];
    return call(button, method);
  }
  // As in the page: pressing the one that is already on turns it off.
  action('like', function (videoId) { return pressLike('onLikeTap', videoId); });
  action('dislike', function (videoId) { return pressLike('onDislikeTap', videoId); });

  function elementFor(selector, data) {
    return all(document, selector).filter(function (element) { return dataOf(element) === data; })[0];
  }

  action('play', function (key) {
    var song = lookUp(key);
    var row = song && elementFor('ytmusic-player-queue-item', song);
    return !!row && press(row.querySelector('ytmusic-play-button-renderer') || row);
  });

  action('selectChip', function (index) {
    var chip = chipsOf(pageState())[index];
    var element = chip && elementFor('ytmusic-chip-cloud-chip-renderer', chip);
    return !!element && press(element.querySelector('a') || element);
  });

  action('saveQueue', function () {
    var button = ((pageState().queue.header || {}).buttons || [])[0];
    var element = button && elementFor('ytmusic-chip-cloud-chip-renderer', button.chipCloudChipRenderer);
    return !!element && press(element.querySelector('a') || element);
  });

  /** The page keeps its place in the queue as a number, which can hold another song after an edit. */
  function keepPlace(playing) {
    // It would start the page's player under native. The page's marked row is right anyway.
    if (followed) { return; }
    var queue = pageState().queue;
    var place = queue.items.indexOf(playing);
    if (place >= 0 && place !== queue.selectedItemIndex) { store().dispatch({ type: 'SET_INDEX', payload: place }); }
  }

  /** The page removes a song a moment after its row is pressed. */
  function keepPlaceAfterRemoval() {
    var queue = pageState().queue;
    var playing = queue.items[currentPlace(queue)];
    var length = queue.items.length;
    var checks = 0;
    var timer = setInterval(function () {
      var now = pageState().queue;
      checks++;
      if (now.items.length === length && now.items.indexOf(playing) >= 0 && checks < REMOVAL_CHECKS) { return; }
      clearInterval(timer);
      if (now.items.length < length) { keepPlace(playing); }
    }, REMOVAL_CHECK_MS);
  }

  /**
   * `to` is the song's place in the queue afterwards. The page works out the move from a drop.
   */
  action('move', function (key, to) {
    var song = lookUp(key);
    var items = pageState().queue.items;
    var queue = control(find('ytmusic-player-queue'));
    var from = items.map(songOf).indexOf(song);
    if (from < 0 || !(to >= 0 && to < items.length) || !queue || typeof queue.onDrop !== 'function') { return false; }
    if (from === to) { return true; }
    var playing = items[currentPlace(pageState().queue)];
    var wrapper = items[from].playlistPanelVideoWrapperRenderer;
    var children = items.map(function () { return null; });
    var dropped = { data: wrapper || song, parentElement: { children: children } };
    children[to] = dropped;
    queue.onDrop({ detail: { dragEl: dropped } });
    keepPlace(playing);
    return true;
  });

  // The native player covers the page's own. That one keeps its place, so the page's layout and its
  // mini bar's position stay as they are. Dialogs are outside it and still show.
  var HIDE_ID = 'onlymusic-native-player';
  var HIDE_CSS = 'ytmusic-player-page, ytmusic-app-layout > ytmusic-player-bar' +
    ' { opacity: 0 !important; pointer-events: none !important; }' +
    // Out of VoiceOver's way too.
    ' ytmusic-app-layout > ytmusic-player-bar, ytmusic-app-layout > ytmusic-player-bar *' +
    ' { visibility: hidden !important; }';

  action('showNative', function (on) {
    var style = document.getElementById(HIDE_ID);
    if (on && !style) {
      style = document.createElement('style');
      style.id = HIDE_ID;
      style.textContent = HIDE_CSS;
      (document.head || document.documentElement).appendChild(style);
    } else if (!on && style) {
      style.remove();
    }
    return true;
  });

  // The page's own menu rows do more than run an endpoint (they fill the queue, open dialogs, ask
  // for a sign-in), so a row is made off screen and pressed.
  var ROWS = {
    menuServiceItemRenderer: 'ytmusic-menu-service-item-renderer',
    menuNavigationItemRenderer: 'ytmusic-menu-navigation-item-renderer',
    toggleMenuServiceItemRenderer: 'ytmusic-toggle-menu-service-item-renderer'
  };
  var ROW_READY_MS = 60;
  var ROW_LIFE_MS = 8000;
  // Sooner than the next snapshot, and for up to three seconds.
  var REMOVAL_CHECK_MS = 30;
  var REMOVAL_CHECKS = 100;

  /** YouTube offers to edit its own mixes too, which nobody can. */
  function editsMix(data) {
    try { return /^RD/.test(data.serviceEndpoint.playlistEditEndpoint.playlistId); } catch (e) { return false; }
  }

  /** The rows this app can run. Download is another kind of row and is left out. */
  function menuRows(song) {
    var items = [];
    var isPagesOwn = !!followed && song === songOf(pageState().queue.items[currentPlace(pageState().queue)]);
    try { items = song.menu.menuRenderer.items || []; } catch (e) { return []; }
    var rows = [];
    items.forEach(function (item) {
      var kind = Object.keys(item)[0];
      if (!ROWS[kind]) { return; }
      var data = item[kind];
      if (editsMix(data)) { return; }
      // Without its own song the page would play the one after it, over native.
      if (isPagesOwn && (data.icon || {}).iconType === 'REMOVE') { return; }
      var on = kind === 'toggleMenuServiceItemRenderer' && isOn(data, song);
      rows.push({
        kind: kind,
        data: data,
        icon: String(((data.icon || data.defaultIcon || {}).iconType) || ''),
        title: on ? text(data.toggledText) || text(data.defaultText) : text(data.text) || text(data.defaultText),
        on: on
      });
    });
    return rows;
  }

  function isOn(data, song) {
    var endpoint = data.defaultServiceEndpoint || {};
    var state = pageState();
    if (endpoint.likeEndpoint) { return likeStatus(state, song.videoId) === 'LIKE'; }
    var token = (endpoint.feedbackEndpoint || {}).feedbackToken;
    var known = token && ((state.toggleStates || {}).feedbackToggleStates || {})[token];
    return typeof known === 'boolean' ? known : !!data.isToggled;
  }

  /** JSON list of `{ id, title, icon, on }`; `id` is for runMenu. */
  api.menu = function (key) {
    try {
      var song = lookUp(key);
      return JSON.stringify(song ? menuRows(song).map(function (row, index) {
        return { id: index + ':' + row.icon, title: row.title, icon: row.icon, on: row.on };
      }) : []);
    } catch (e) { return '[]'; }
  };

  action('runMenu', function (key, id) {
    var song = lookUp(key);
    var row = song && menuRows(song).filter(function (item, index) { return index + ':' + item.icon === id; })[0];
    if (!row) { return false; }
    if (row.icon === 'REMOVE') { keepPlaceAfterRemoval(); }
    return pressRow(row);
  });

  function pressRow(row) {
    offScreen(ROWS[row.kind], row.data, function (element) {
      press(element.querySelector('a, tp-yt-paper-item') || element);
    });
    return true;
  }

  /** Makes one of the page's elements where nobody sees it, and runs `act` on it once it is ready. */
  function offScreen(name, data, act) {
    var host = document.createElement('div');
    host.style.cssText = 'position:fixed;left:-9999px;top:0;width:300px;height:60px;overflow:hidden';
    host.setAttribute('aria-hidden', 'true');
    var element = document.createElement(name);
    host.appendChild(element);
    find('ytmusic-app').appendChild(host);
    element.data = data;
    setTimeout(function () { act(element); }, ROW_READY_MS);
    // It hears the answer to its own request, so it stays for a while.
    setTimeout(function () { host.remove(); }, ROW_LIFE_MS);
  }

  // ===========================================================================
  // Lyrics and comments
  // ===========================================================================

  var COMMENT_LIMIT = 40;
  var TAB_CHECK_MS = 200;
  var TAB_CHECKS = 25;

  function request(endpoint, body) {
    body.context = window.ytcfg.get('INNERTUBE_CONTEXT');
    return fetch('/youtubei/v1/' + endpoint + '?prettyPrint=false', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body)
    }).then(function (response) {
      if (!response.ok) { throw new Error('http ' + response.status); }
      return response.json();
    });
  }

  /**
   * Native plays this song and the page stays where it is. Its like button, lyrics and comments are
   * asked for once. '' or the page's own song: the page is right again.
   */
  action('follow', function (videoId) {
    var state = pageState();
    var own = state && songOf(state.queue.items[currentPlace(state.queue)]);
    if (!videoId || (own && own.videoId === videoId)) {
      if (followed) { followed = null; scheduleReport(); }
      return true;
    }
    if (followed && followed.videoId === videoId) { return true; }
    var song = followed = { videoId: String(videoId), tabs: null, like: null };
    scheduleReport();
    request('next', { videoId: song.videoId }).then(function (answer) {
      try {
        song.tabs = answer.contents.singleColumnMusicWatchNextResultsRenderer.tabbedRenderer
          .watchNextTabbedResultsRenderer.tabs.map(function (tab) { return tab.tabRenderer || {}; });
      } catch (e) { song.tabs = []; }
      try {
        song.like = answer.playerOverlays.playerOverlayRenderer.actions
          .map(function (item) { return item.likeButtonRenderer; }).filter(present)[0] || null;
      } catch (e) { /* no like button */ }
    }).catch(function (e) {
      song.tabs = [];
      log('warn', 'follow failed: ' + ((e && e.message) || 'error').slice(0, 60));
    }).then(scheduleReport);
    return true;
  });

  /** The web player goes on: its place is put right if the queue has changed under native. */
  action('takeBack', function () {
    if (followed) { followed = null; scheduleReport(); }
    var queue = pageState().queue;
    keepPlace(queue.items[currentPlace(queue)]);
    return true;
  });

  function currentVideoId() {
    if (followed) { return followed.videoId; }
    var state = pageState();
    var song = state && songOf(state.queue.items[currentPlace(state.queue)]);
    return song ? String(song.videoId) : '';
  }

  /**
   * The page's tabs follow the song about 0.7 s late, and lead to the last song's lyrics and comments
   * until then. The comments token holds the ID of its song.
   */
  function tabsAreLate() {
    if (followed) { return !followed.tabs; }
    try {
      var queue = pageState().queue;
      var token = commentsToken(pageState());
      var inside = window.atob(decodeURIComponent(token).replace(/-/g, '+').replace(/_/g, '/'));
      var current = currentVideoId();
      if (!token || inside.indexOf(current) >= 0) { return false; }
      return queue.items.concat(queue.automixItems || []).map(songOf).some(function (song) {
        return !!song && inside.indexOf(song.videoId) >= 0;
      });
    } catch (e) { return false; }
  }

  function whenTabsFollow() {
    return new Promise(function (resolve) {
      var checks = 0;
      (function check() {
        var late = tabsAreLate();
        if (!late || ++checks > TAB_CHECKS) { resolve(!late); } else { setTimeout(check, TAB_CHECK_MS); }
      })();
    });
  }

  /** Remembers the last song's answer. A failure isn't kept, and answers ''. */
  function loader(name, identify, load) {
    var kept = null;
    api[name] = function () { return whenTabsFollow().then(function (follow) { return follow ? answer() : ''; }); };

    function answer() {
      var id;
      try { id = identify(pageState()); } catch (e) { id = ''; }
      if (!id) { return Promise.resolve(''); }
      if (!kept || kept.id !== id) {
        var entry = { id: id };
        entry.answer = load(id, currentVideoId()).then(JSON.stringify).catch(function (e) {
          if (kept === entry) { kept = null; }
          log('warn', name + ' failed: ' + ((e && e.message) || 'error').slice(0, 60));
          return '';
        });
        kept = entry;
      }
      return kept.answer;
    }
  }

  // JSON `{ videoId, text, source }`.
  loader('lyrics', lyricsId, function (id, videoId) {
    return request('browse', { browseId: id }).then(function (answer) {
      var shelves = ((answer.contents || {}).sectionListRenderer || {}).contents || [];
      var shelf = shelves.map(function (item) { return item.musicDescriptionShelfRenderer; }).filter(present)[0] || {};
      return { videoId: videoId, text: text(shelf.description), source: text(shelf.footer) };
    });
  });

  // JSON `{ videoId, count, comments: [{ id, author, avatar, text, time, likes }] }`.
  loader('comments', commentsToken, function (token, videoId) {
    return request('next', { continuation: token }).then(function (answer) {
      var byKey = {};
      (((answer.frameworkUpdates || {}).entityBatchUpdate || {}).mutations || []).forEach(function (mutation) {
        var comment = (mutation.payload || {}).commentEntityPayload;
        if (comment) { byKey[comment.key] = comment; }
      });
      var count = '';
      var keys = [];
      (answer.onResponseReceivedEndpoints || []).forEach(function (received) {
        var list = received.reloadContinuationItemsCommand || received.appendContinuationItemsAction || {};
        (list.continuationItems || []).forEach(function (item) {
          if (item.commentsHeaderRenderer) { count = text(item.commentsHeaderRenderer.countText); }
          try { keys.push(item.commentThreadRenderer.commentViewModel.commentViewModel.commentKey); } catch (e) { /* not a comment */ }
        });
      });
      return {
        videoId: videoId,
        count: Number(count.replace(/\D/g, '')) || 0,
        comments: keys.map(function (key) { return byKey[key]; }).filter(present).slice(0, COMMENT_LIMIT).map(function (comment) {
          var details = comment.properties || {};
          var author = comment.author || {};
          return {
            id: String(details.commentId || comment.key),
            author: String(author.displayName || ''),
            avatar: String(author.avatarThumbnailUrl || ''),
            text: String((details.content || {}).content || ''),
            time: String(details.publishedTime || ''),
            likes: String((comment.toolbar || {}).likeCountNotliked || '').trim()
          };
        })
      };
    });
  });

  // ===========================================================================
  // Reporting changes
  // ===========================================================================

  var SETTLE_MS = 120;
  var FIND_STORE_MS = 500;
  var reported = '';
  var reportTimer = null;

  function report() {
    reportTimer = null;
    var snapshot = api.snapshot();
    if (snapshot === reported) { return; }
    reported = snapshot;
    post({ type: 'playerSnapshot', snapshot: snapshot });
  }

  // The page changes its store many times in a row, and its elements just after that.
  function scheduleReport() {
    if (reportTimer === null) { reportTimer = setTimeout(report, SETTLE_MS); }
  }

  /** The page shows, hides and opens its player without always changing its store. */
  function watchLayout() {
    var layout = find('ytmusic-app-layout');
    if (!layout || typeof window.MutationObserver !== 'function') { return; }
    new window.MutationObserver(scheduleReport)
      .observe(layout, { attributes: true, attributeFilter: ['player-visible', 'player-page-open'] });
  }

  function connect() {
    try {
      if (!store() || !pageState()) { return false; }
      store().subscribe(scheduleReport);
      window.addEventListener('resize', scheduleReport);
      watchLayout();
      scheduleReport();
      return true;
    } catch (e) { return false; }
  }

  var search = setInterval(function () { if (connect()) { clearInterval(search); } }, FIND_STORE_MS);

  post({ type: 'scriptInstalled', script: SCRIPT, version: VERSION });
})();
