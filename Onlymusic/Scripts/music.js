// Onlymusic — music.js
// Injection: document start, top frame, page world.
// Spec: docs/USERSCRIPTS.md §3.
//
// YouTube Music specific glue that does not belong in the generic background/adblock layers:
//   1. Player transport on `window.__onlymusic` (playerApi first, DOM/video fallbacks):
//      play/pause/seek, next/previous (lock-screen remote next/previous), state.
//   2. Auto-continue the "Are you there?" / still-listening prompts that would otherwise
//      pause a long background listening session.
//   3. Refresh `window._lact` every minute so YouTube Music's idle check does not go stale
//      during long background playback (same trick NouTube uses for YouTube).
//   4. A tiny state reporter for diagnostics (player events are logged at debug level).
//   5. streamProbe(): what audio streams the page itself was offered (diagnostics only).
//   6. Hand-over to and from the native player (App side: Playback/NativePlayback.swift).
(function () {
  'use strict';

  var VERSION = '0.7.0';
  var SCRIPT = 'music';

  function post(payload) {
    try {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.onlymusic) { handlers.onlymusic.postMessage(payload); }
    } catch (e) { /* bridge unavailable: never break the page */ }
  }

  function log(level, message) {
    post({ type: 'log', script: SCRIPT, level: level, message: String(message).slice(0, 500) });
  }

  if (window.__onlymusic) { return; }

  var isTopFrame = false;
  try { isTopFrame = window.top === window; } catch (e) { isTopFrame = false; }

  var isMusicHost = false;
  try { isMusicHost = /(^|\.)music\.youtube\.com$/.test(location.hostname); } catch (e) { isMusicHost = false; }

  var api = window.__onlymusic = { version: VERSION };

  if (!isTopFrame || !isMusicHost) {
    post({ type: 'scriptInstalled', script: SCRIPT, version: VERSION });
    return;
  }

  // ===========================================================================
  // Player access (playerApi first, then <video> / DOM)
  // ===========================================================================

  function currentVideo() {
    try {
      return document.querySelector('video.html5-main-video') || document.querySelector('video');
    } catch (e) { return null; }
  }

  /**
   * YouTube Music's player API. As of the 2026-12 web build it lives on
   * `ytmusic-player.playerApi` (and `#movie_player` for the underlying player). The Wiz
   * miniplayer experiment moves the controls but the same playerApi is still the stable
   * transport; all calls are guarded so a DOM redesign degrades to the <video> element.
   */
  function playerApi() {
    try {
      var el = document.querySelector('ytmusic-player');
      if (el && el.playerApi && typeof el.playerApi.getPlayerState === 'function') { return el.playerApi; }
    } catch (e) {}
    try {
      var mp = document.querySelector('#movie_player');
      if (mp && typeof mp.getPlayerState === 'function' && typeof mp.getCurrentTime === 'function') { return mp; }
    } catch (e) {}
    return null;
  }

  // True during our own calls, so that the player bar's hooks (connectBar) let them through.
  var ownCall = false;

  function callApi(names, args) {
    var p = playerApi();
    if (!p) { return false; }
    ownCall = true;
    try {
      for (var i = 0; i < names.length; i++) {
        try {
          if (typeof p[names[i]] === 'function') {
            p[names[i]].apply(p, args || []);
            return true;
          }
        } catch (e) { /* try the next API name */ }
      }
    } finally { ownCall = false; }
    return false;
  }

  function clickFirst(selectors) {
    for (var i = 0; i < selectors.length; i++) {
      try {
        var el = document.querySelector(selectors[i]);
        if (el && el.isConnected !== false) {
          el.click();
          return true;
        }
      } catch (e) {}
    }
    return false;
  }

  var NEXT_SELECTORS = [
    'ytmusic-player-bar .next-button',
    'ytmusic-player-controls .next-button',
    'tp-yt-paper-icon-button.next-button',
    'button.next-button',
    '[aria-label="Next song"]',
    '[aria-label="Next track"]',
    '[title="Next song"]',
    '[title="Next track"]'
  ];
  var PREVIOUS_SELECTORS = [
    'ytmusic-player-bar .previous-button',
    'ytmusic-player-controls .previous-button',
    'tp-yt-paper-icon-button.previous-button',
    'button.previous-button',
    '[aria-label="Previous song"]',
    '[aria-label="Previous track"]',
    '[title="Previous song"]',
    '[title="Previous track"]'
  ];

  function state() {
    var p = playerApi();
    var v = currentVideo();
    var out = {
      videoId: '',
      title: '',
      artist: '',
      currentTime: 0,
      duration: 0,
      playing: false,
      // Playing, paused or waiting for data; not ended, stopped or never started.
      started: false,
      rate: 1,
      hasPlayerApi: !!p
    };
    if (p) {
      try {
        var d = p.getVideoData && p.getVideoData();
        if (d) {
          out.videoId = String(d.video_id || d.videoId || '');
          out.title = String(d.title || '');
          out.artist = String(d.author || '');
        }
      } catch (e) {}
      try {
        if (typeof p.getCurrentTime === 'function') {
          var ct = Number(p.getCurrentTime());
          if (isFinite(ct)) { out.currentTime = ct; }
        }
      } catch (e) {}
      try {
        if (typeof p.getDuration === 'function') {
          var dur = Number(p.getDuration());
          if (isFinite(dur) && dur > 0) { out.duration = dur; }
        }
      } catch (e) {}
      try {
        if (typeof p.getPlayerState === 'function') {
          var ps = Number(p.getPlayerState());
          out.playing = ps === 1;
          out.started = ps >= 1 && ps <= 3;
        }
      } catch (e) {}
    }
    if (v) {
      try {
        if ((!out.duration || !isFinite(out.duration)) && isFinite(v.duration)) { out.duration = Number(v.duration); }
        if (!out.currentTime && isFinite(v.currentTime)) { out.currentTime = Number(v.currentTime); }
        if (!p) { out.playing = !!(v.paused === false && v.ended === false); }
        if (isFinite(v.playbackRate)) { out.rate = Number(v.playbackRate); }
      } catch (e) {}
    }
    return out;
  }

  api.getState = state;
  api.hasPlayerApi = function () { return !!playerApi(); };

  api.play = function () {
    if (callApi(['playVideo', 'play'])) { return true; }
    var v = currentVideo();
    if (v && v.play) {
      try { var p = v.play(); if (p && p.catch) { p.catch(function () {}); } return true; } catch (e) {}
    }
    return false;
  };

  api.pause = function () {
    if (callApi(['pauseVideo', 'pause'])) { return true; }
    var v = currentVideo();
    if (v && v.pause) { try { v.pause(); return true; } catch (e) {} }
    return false;
  };

  api.seek = function (seconds) {
    var t = Number(seconds);
    if (!isFinite(t) || t < 0) { return false; }
    if (callApi(['seekTo'], [t, true])) { return true; }
    var v = currentVideo();
    if (v) { try { v.currentTime = t; return true; } catch (e) {} }
    return false;
  };

  api.next = function () {
    if (callApi(['nextVideo', 'next', 'seekToNext'])) { return true; }
    return clickFirst(NEXT_SELECTORS);
  };

  api.previous = function () {
    if (callApi(['previousVideo', 'previous', 'seekToPrevious'])) { return true; }
    return clickFirst(PREVIOUS_SELECTORS);
  };

  /** Tells background.js that the user wants the coming track to play. */
  function noteSkip() {
    try {
      var bg = window.__onlymusicBg;
      if (bg && typeof bg.remoteSkip === 'function') { bg.remoteSkip(); }
    } catch (e) { /* the skip itself still works */ }
  }

  // Lock-screen remote next/previous (WebFallbackRemoteControl -> here).
  api.remoteNext = function () {
    noteSkip();
    var ok = api.next();
    if (ok) { log('info', 'remote next'); }
    return ok;
  };
  api.remotePrevious = function () {
    noteSkip();
    var ok = api.previous();
    if (ok) { log('info', 'remote previous'); }
    return ok;
  };

  api.currentTime = function () { return state().currentTime; };

  function mediaMetadata() {
    try { return (navigator.mediaSession && navigator.mediaSession.metadata) || null; } catch (e) { return null; }
  }

  /** Address of the largest artwork, or ''. */
  function artworkURL() {
    try {
      var list = mediaMetadata().artwork;
      return String(list[list.length - 1].src || '');
    } catch (e) { return ''; }
  }

  function textIn(root, selector) {
    try {
      var el = root && root.querySelector(selector);
      return el ? (el.textContent || '').trim() : '';
    } catch (e) { return ''; }
  }

  /**
   * JSON with everything the lock screen and the between-tracks guard need. Title and artist come
   * from the page's media session, then playerApi, then the player bar, then `document.title`.
   */
  api.nowPlaying = function () {
    var p = playerApi();
    var v = currentVideo();
    var s = state();
    var meta = mediaMetadata() || {};
    var out = {
      videoId: s.videoId,
      title: String(meta.title || s.title),
      artist: String(meta.artist || s.artist),
      artwork: artworkURL(),
      duration: Math.max(0, s.duration),
      elapsed: v && isFinite(v.currentTime) ? Number(v.currentTime) : 0,
      rate: s.rate > 0 ? s.rate : 1,
      playing: !!(v && !v.paused && !v.ended),
      buffering: !!(v && v.readyState < 3),
      ended: !!(v && v.ended),
      endOfQueue: false,
      ad: adShowing(),
      // background.js says background audio is meant to be running.
      intent: false
    };
    if (p) {
      try {
        // Not `s.currentTime`: at a track change it falls back to the old track's position.
        var time = Number(p.getCurrentTime());
        if (isFinite(time)) { out.elapsed = time; }
      } catch (e) {}
      try {
        var playerState = Number(p.getPlayerState());
        if (playerState === 1) { out.playing = true; }
        if (playerState === 2 || playerState === 0) { out.playing = false; }
        if (playerState === 3) { out.buffering = true; }
        if (playerState === 0) { out.ended = true; }
      } catch (e) {}
    }
    out.elapsed = Math.max(0, out.elapsed);
    try {
      if (!out.title || !out.artist) {
        var bar = document.querySelector('ytmusic-player-bar, ytmusic-player');
        out.title = out.title || textIn(bar, '.title, .song-title, [slot="title"], .content-info-wrapper .title');
        out.artist = out.artist || textIn(bar, '.subtitle, .byline, .artist, [slot="byline"], .content-info-wrapper .subtitle');
      }
    } catch (e) {}
    if (!out.title) { out.title = String(document.title || '').replace(/\s*-\s*YouTube Music\s*$/, ''); }
    try {
      var queue = document.querySelectorAll('ytmusic-player-queue-item');
      out.endOfQueue = queue.length > 0 && queue[queue.length - 1].hasAttribute('selected');
    } catch (e) {}
    try { out.intent = !!window.__onlymusicBg.shouldBePlaying(); } catch (e) {}
    return JSON.stringify(out);
  };

  /** After a page crash: false until the track is loaded again, then puts it back. */
  api.restore = function (videoId, time, playing) {
    if (!videoId || state().videoId !== videoId) { return false; }
    api.seek(Math.max(0, Number(time) || 0));
    if (playing) { api.play(); } else { api.pause(); }
    return true;
  };

  // ===========================================================================
  // Native stream test, page half (docs/NATIVE_AUDIO.md, N0)
  // ===========================================================================

  /**
   * JSON describing the audio streams in the page's own player response, or '' without a
   * player. Reads what is already there: no request, and no addresses in the answer.
   */
  api.streamProbe = function () {
    try {
      var p = playerApi();
      if (!p) { return ''; }
      var current = state().videoId;
      var response = (typeof p.getPlayerResponse === 'function' && p.getPlayerResponse()) || {};
      var details = response.videoDetails || {};
      var streaming = response.streamingData || {};
      var out = {
        videoId: current,
        // The response can still describe the previous track just after a change.
        matches: !!current && details.videoId === current,
        trackType: String(details.musicVideoType || ''),
        audioFormats: 0,
        direct: [],
        ciphered: [],
        hls: !!streaming.hlsManifestUrl,
        sabr: !!streaming.serverAbrStreamingUrl,
        ads: false
      };
      var formats = streaming.adaptiveFormats || [];
      for (var i = 0; i < formats.length; i++) {
        var format = formats[i] || {};
        if (!/^audio\//.test(String(format.mimeType || ''))) { continue; }
        out.audioFormats += 1;
        if (format.url) { out.direct.push(Number(format.itag)); }
        else if (format.signatureCipher || format.cipher) { out.ciphered.push(Number(format.itag)); }
      }
      // adblock.js has already removed the ad fields, so it says whether there were any.
      var ads = window.__onlymusicAds;
      out.ads = !!(ads && ads.adVideos && ads.adVideos.indexOf(current) >= 0);
      return JSON.stringify(out);
    } catch (e) {
      log('warn', 'stream probe failed: ' + ((e && e.name) || 'error'));
      return '';
    }
  };

  /** JSON `{ page, title, artist }` of the loaded track (`page` as in streamProbe), or ''. */
  api.loadedTrack = function () {
    var probe = api.streamProbe();
    var s = state();
    return probe && s.videoId ? JSON.stringify({ page: JSON.parse(probe), title: s.title, artist: s.artist }) : '';
  };

  // ===========================================================================
  // Hand-over to and from the native player (docs/NATIVE_AUDIO.md, N1)
  // ===========================================================================

  // While `active`, native owns the sound. background.js reads this and stands down.
  var native = { active: false, playing: false, videoId: '', yieldedAt: 0, time: 0, since: 0 };
  var HOLD_TICK_MS = 100;
  var HOLD_STEADY_MS = 500;
  var HOLD_LIMIT_MS = 2000;
  var holdTimer = null;
  window.__onlymusicHandoff = {
    active: function () { return native.active; },
    isPlaying: function () { return native.active && native.playing; }
  };

  // Lock-screen, Control Center and headphone buttons can reach WebKit instead of the app, and
  // would start the paused page. While native is active they are passed on to it; otherwise the
  // page's own handlers are untouched.
  var ACTIONS = ['play', 'pause', 'nexttrack', 'previoustrack', 'seekto'];
  var pageHandlers = {};
  var setHandler = null;
  try {
    var session = navigator.mediaSession;
    if (session && typeof session.setActionHandler === 'function') {
      setHandler = session.setActionHandler.bind(session);
      session.setActionHandler = function (action, handler) {
        pageHandlers[action] = handler;
        if (native.active && ACTIONS.indexOf(action) >= 0) { return; }
        setHandler(action, handler);
      };
    }
  } catch (e) { setHandler = null; }

  function routeCommands(toNative) {
    if (!setHandler) { return; }
    ACTIONS.forEach(function (action) {
      try {
        setHandler(action, toNative ? function (details) {
          post({ type: 'nativeCommand', action: action, time: Number(details && details.seekTime) || 0 });
        } : pageHandlers[action] || null);
      } catch (e) { /* action not supported */ }
    });
  }

  // YouTube Music draws its player bar from the paused page, so while native is active the bar is
  // told native's state, and its buttons and slider are passed on to native. Internal to the page:
  // if any of it is missing the bar stays as the page draws it, and native isn't affected.
  var BAR_SELECTOR = 'ytmusic-player-controls, ytmusic-player-bar';
  var BAR_ACTIONS = { playVideo: 'play', pauseVideo: 'pause', seekTo: 'seekto' };
  var barHooks = [];

  function playerBars() {
    var found = [];
    // The full player holds a hidden mini player bar of its own, so there are two of those.
    Array.prototype.forEach.call(document.querySelectorAll(BAR_SELECTOR), function (element) {
      try {
        var control = element.polymerController || element;
        if (control.playerApi && typeof control.onVideoProgress === 'function' &&
            typeof element.dispatch === 'function') { found.push({ element: element, control: control }); }
      } catch (e) { /* not this one */ }
    });
    return found;
  }

  function ownsLoadedTrack() {
    return native.active && state().videoId === native.videoId;
  }

  /** The bar's play, pause and seek go to native; for another track they reach the page. */
  function connectBar(target) {
    if (barHooks.some(function (hook) { return hook.target === target; })) { return; }
    Object.keys(BAR_ACTIONS).forEach(function (name) {
      var original = target[name];
      if (typeof original !== 'function') { return; }
      var replacement = function (time) {
        if (ownCall || !ownsLoadedTrack()) { return original.apply(target, arguments); }
        var action = BAR_ACTIONS[name];
        if (action === 'seekto') {
          if (!isFinite(Number(time))) { return undefined; }
          native.time = Math.max(0, Number(time));
        }
        post({ type: 'nativeCommand', action: action, time: action === 'seekto' ? native.time : 0, bar: true });
        if (action === 'seekto') { showNativeInBar(); }
        return undefined;
      };
      target[name] = replacement;
      barHooks.push({ target: target, name: name, original: original, replacement: replacement });
    });
  }

  function disconnectBar() {
    barHooks.forEach(function (hook) {
      if (hook.target[hook.name] === hook.replacement) { hook.target[hook.name] = hook.original; }
    });
    barHooks = [];
  }

  function drawBar(bars, playing, time) {
    var drawn = false;
    bars.forEach(function (bar) {
      try {
        if (bar.control.playing !== playing) { bar.element.dispatch({ type: 'SET_IS_PLAYING', payload: playing }); }
        // Leaves the slider alone while it is being dragged.
        bar.control.onVideoProgress(time);
        drawn = true;
      } catch (e) { /* the other bar may still work */ }
    });
    return drawn;
  }

  /** False if the bar couldn't be connected. */
  function showNativeInBar() {
    if (!ownsLoadedTrack()) { return false; }
    var bars = playerBars();
    try { bars.forEach(function (bar) { connectBar(bar.control.playerApi); }); } catch (e) { return false; }
    return drawBar(bars, native.playing, native.time);
  }

  // WebKit doesn't offer muted media to Now Playing. Without this the paused page can keep its own
  // entry on the lock screen, with a play button and an old position. The element is muted, not
  // YouTube's player, so no setting is saved.
  // iOS chooses the next lock-screen entry at the moment WebKit's ends, and doesn't look again. So
  // native must be known as playing by then, or the lock screen stays empty.
  var MUTE_AFTER_MS = 800;
  var mutedPage = null;

  function mutePage() {
    var v = currentVideo();
    if (!v) { return; }
    if (!mutedPage || mutedPage.video !== v) {
      unmutePage();
      mutedPage = { video: v, was: !!v.muted };
    }
    if (!v.muted) { v.muted = true; }
  }

  function unmutePage() {
    if (!mutedPage) { return; }
    mutedPage.video.muted = mutedPage.was;
    mutedPage = null;
  }

  function endNative() {
    stopTaking();
    stopHold();
    unmutePage();
    native.active = false;
    native.playing = false;
    disconnectBar();
    routeCommands(false);
    var v = currentVideo();
    if (v) { drawBar(playerBars(), !v.paused && !v.ended, Number(v.currentTime) || 0); }
  }

  function adShowing() {
    try {
      var p = playerApi();
      return !!(p && typeof p.getPresentingPlayerType === 'function' && p.getPresentingPlayerType() === 2);
    } catch (e) { return false; }
  }

  // While the page loads or reloads its stream, its position can read 0.
  function settled(v) {
    try {
      var p = playerApi();
      return !!v && v.readyState >= 3 && !v.seeking && !(p && p.getPlayerState() === 3);
    } catch (e) { return false; }
  }

  /**
   * Pauses the page for native. JSON `{ time, artwork }`, 'wait' while its position can't be
   * trusted, or '' if the page can't hand over.
   */
  api.yieldToNative = function (videoId) {
    var bg = window.__onlymusicBg;
    var s = state();
    if (native.active || !videoId || s.videoId !== videoId || adShowing() ||
        !bg || typeof bg.remotePause !== 'function') { return ''; }
    if (!settled(currentVideo())) { return 'wait'; }
    native.active = true;
    native.playing = true;
    native.videoId = videoId;
    native.yieldedAt = s.currentTime;
    native.time = s.currentTime;
    native.since = Date.now();
    routeCommands(true);
    bg.remotePause();
    showNativeInBar();
    return JSON.stringify({ time: s.currentTime, artwork: artworkURL() });
  };

  /** Native's state, about once a second. True if the page's player bar shows it. */
  api.updateNative = function (playing, time) {
    if (!native.active) { return false; }
    native.playing = !!playing;
    if (time !== null && isFinite(Number(time))) { native.time = Math.max(0, Number(time)); }
    // YouTube can replace or unmute the element.
    var settled = native.playing && Date.now() - native.since >= MUTE_AFTER_MS;
    if (ownsLoadedTrack() && (mutedPage || settled)) { mutePage(); }
    return showNativeInBar();
  };

  /** Native is done. `time` null leaves the page's own position alone. */
  api.resumeFromNative = function (videoId, time, playing) {
    endNative();
    if (state().videoId !== videoId) { return false; }
    if (time !== null) {
      api.seek(time);
      drawBar(playerBars(), false, time);
    }
    var bg = window.__onlymusicBg;
    if (playing && bg && typeof bg.remotePlay === 'function') { return bg.remotePlay(); }
    return true;
  };

  // Native is done with a song the page doesn't have loaded: it played on from its own queue.
  var TAKE_TICK_MS = 100;
  var TAKE_LIMIT_MS = 15000;
  var takeTimer = null;

  function stopTaking() {
    clearInterval(takeTimer);
    takeTimer = null;
  }

  /** `key` is the song's row (player.js). False if the page can't play it. */
  api.takeSong = function (key, videoId, time, playing) {
    var before = state().videoId;
    if (before === videoId) { return api.resumeFromNative(videoId, time, playing); }
    endNative();
    var player = window.__onlymusicPlayer;
    noteSkip();
    if (!player || typeof player.play !== 'function' || !player.play(key)) { return false; }
    var startedAt = Date.now();
    takeTimer = setInterval(function () {
      var s = state();
      // It can load the song's other version, so any new song counts.
      if (s.videoId && s.videoId !== before && settled(currentVideo())) {
        stopTaking();
        if (time > 1) { api.seek(time); }
        if (playing) { window.__onlymusicBg.remotePlay(); } else { window.__onlymusicBg.remotePause(); }
        log('info', 'song taken from native after ' + (Date.now() - startedAt) + ' ms');
      } else if (Date.now() - startedAt > TAKE_LIMIT_MS) {
        stopTaking();
        log('warn', 'song not taken from native');
      }
    }, TAKE_TICK_MS);
    return true;
  };

  /** Native plays on although the page had the sound: it couldn't be heard. Answers the page's song. */
  api.holdForNative = function () {
    stopTaking();
    var s = state();
    native.active = true;
    native.playing = true;
    native.videoId = s.videoId;
    native.yieldedAt = native.time = s.currentTime;
    native.since = Date.now();
    routeCommands(true);
    try { window.__onlymusicBg.remotePause(); } catch (e) { api.pause(); }
    return s.videoId;
  };

  /** Native is done and another track is wanted. */
  api.skipFromNative = function (forward) {
    endNative();
    return forward ? api.remoteNext() : api.remotePrevious();
  };

  // The page started playing. Where it handed over, this was its play button: the page pauses
  // again and native gets the press. Another track or position takes the sound back.
  document.addEventListener('play', function (event) {
    var v = currentVideo();
    if (!native.active || !event || event.target !== v) { return; }
    // Already being paused again: the page restarting itself, not another press.
    if (holdTimer) { return; }
    var untouched = state().videoId === native.videoId &&
      Math.abs(Number(v.currentTime) - native.yieldedAt) < 1;
    if (untouched) {
      window.__onlymusicBg.remotePause();
      holdPage();
    }
    reportPagePlaying(untouched);
  }, true);

  // The page redraws its bar as paused when its own player pauses.
  document.addEventListener('pause', function (event) {
    if (!native.active || !event || event.target !== currentVideo()) { return; }
    setTimeout(showNativeInBar, 50);
  }, true);

  function reportPagePlaying(untouched) {
    // It gets the sound back: audible at once.
    if (!untouched) { unmutePage(); }
    post({ type: 'pagePlaying', videoId: state().videoId, untouched: untouched });
  }

  function stopHold() {
    clearInterval(holdTimer);
    holdTimer = null;
  }

  // WebKit can ignore a pause while the sound changes hands (iPhone, 2026-12-26), so one request
  // isn't enough: repeat it until the page stays paused. If it won't, it gets the sound back, so
  // that the page never runs while native counts as the owner.
  function holdPage() {
    var startedAt = Date.now();
    var pausedSince = 0;
    var tries = 0;
    var lastTime = native.yieldedAt;
    stopHold();
    holdTimer = setInterval(function () {
      var v = currentVideo();
      var now = Date.now();
      var time = Number(v && v.currentTime);
      if (!v || state().videoId !== native.videoId || Math.abs(time - lastTime) > 1.5) {
        // The user picked something else meanwhile.
        stopHold();
        if (v && !v.paused) { reportPagePlaying(false); }
        return;
      }
      lastTime = time;
      if (v.paused) {
        pausedSince = pausedSince || now;
        if (now - pausedSince < HOLD_STEADY_MS) { return; }
        stopHold();
        native.yieldedAt = time;
        if (tries) { log('info', 'page paused again after ' + tries + ' more tries, ' + (pausedSince - startedAt) + ' ms'); }
        return;
      }
      pausedSince = 0;
      if (now - startedAt > HOLD_LIMIT_MS) {
        stopHold();
        log('warn', 'the page would not pause: it gets the sound back');
        reportPagePlaying(false);
        return;
      }
      tries += 1;
      api.pause();
      try { v.pause(); } catch (e) { /* tried again on the next tick */ }
    }, HOLD_TICK_MS);
  }

  // ===========================================================================
  // "Are you there?" / still-listening prompts
  // ===========================================================================

  var AFFIRMATIVE_RE = /^\s*(yes|i'?m still (here|listening)|i am still (here|listening)|still (here|listening)|continue|continue listening|keep listening)\s*$/i;
  // `ok` / `play` are too generic anywhere but the dedicated "Are you there?" element.
  var YOU_THERE_RE = /^\s*(ok|play)\s*$/i;
  var IDLE_PROMPT_RE = /still (watching|listening|there|here)|are you (still )?there|(video|music) paused/i;

  /**
   * YouTube Music pauses long sessions with an "Are you there?" dialog
   * (`ytmusic-you-there-renderer`). Its affirmative button keeps the session alive. Generic
   * `yt-confirm-dialog-renderer` prompts ("Still listening?") are handled the same way.
   * Only idle prompts are answered (the dedicated element, or idle wording), and only by a
   * button whose whole text or aria-label matches. Other confirm dialogs are never touched.
   */
  function sweepStillThere() {
    var dialogs;
    try {
      dialogs = document.querySelectorAll('ytmusic-you-there-renderer, ytmusic-confirm-dialog-renderer, yt-confirm-dialog-renderer, ytd-confirm-dialog-renderer');
    } catch (e) { return; }
    for (var i = 0; i < dialogs.length && i < 8; i++) {
      var dialog = dialogs[i];
      try {
        if (!dialog || !dialog.isConnected) { continue; }
        var now = Date.now();
        if (dialog.__onlymusicHandledAt && now - dialog.__onlymusicHandledAt < 1500) { continue; }
        var youThere = String(dialog.tagName || '').toLowerCase() === 'ytmusic-you-there-renderer';
        if (!youThere && !IDLE_PROMPT_RE.test(dialog.textContent || '')) { continue; }
        var buttons = dialog.querySelectorAll('button, tp-yt-paper-button, yt-button-shape button, [role="button"]');
        for (var b = 0; b < buttons.length; b++) {
          var text = (buttons[b].textContent || '').trim();
          var aria = (buttons[b].getAttribute('aria-label') || '').trim();
          var label = text || aria;
          if (AFFIRMATIVE_RE.test(text) || AFFIRMATIVE_RE.test(aria) ||
              (youThere && (YOU_THERE_RE.test(text) || YOU_THERE_RE.test(aria)))) {
            dialog.__onlymusicHandledAt = now;
            try { buttons[b].click(); } catch (e) {}
            log('info', 'auto-continued "' + label.slice(0, 40) + '" prompt');
            break;
          }
        }
      } catch (e) {}
    }
  }

  // ===========================================================================
  // Idle check heartbeat
  // ===========================================================================

  function heartbeat() {
    try { window._lact = Date.now(); } catch (e) {}
  }
  heartbeat();
  setInterval(heartbeat, 60 * 1000);

  // ===========================================================================
  // Diagnostics state reporter
  // ===========================================================================

  var lastReported = '';
  var ticksSincePost = 0;
  function reportState(force) {
    var s = state();
    var event = '';
    var key = s.videoId + '|' + (s.playing ? '1' : '0') + '|' + s.title;
    // While playing, report the position every 5 s so native can restore it after a page crash.
    ticksSincePost += 1;
    if (!force && key === lastReported) {
      if (s.playing && ticksSincePost >= 5) { postPlayer('progress', s); }
      return;
    }
    var hadPrevious = !!lastReported;
    if (hadPrevious) {
      var prev = lastReported.split('|');
      if (prev[0] !== s.videoId) { event = 'videoChanged'; }
      else if (prev[1] !== (s.playing ? '1' : '0')) { event = s.playing ? 'playing' : 'paused'; }
    }
    lastReported = key;
    if (event === '' && !hadPrevious && s.videoId) { event = 'videoChanged'; }
    if (!event) { return; }
    postPlayer(event, s);
    if (event === 'videoChanged') {
      log('debug', 'track: "' + s.title.slice(0, 60) + '" / ' + s.artist.slice(0, 40) + ' api=' + (s.hasPlayerApi ? 1 : 0));
    }
  }

  function postPlayer(event, s) {
    ticksSincePost = 0;
    post({
      type: 'player',
      playing: s.playing,
      event: event,
      videoId: s.videoId,
      title: s.title,
      artist: s.artist,
      currentTime: s.currentTime,
      duration: s.duration,
      rate: s.rate
    });
  }

  setInterval(function () { reportState(false); }, 1000);
  setTimeout(function () { reportState(true); }, 2000);

  // ===========================================================================
  // DOM observer for the idle prompt
  // ===========================================================================

  var sweepTimer = null;
  function scheduleSweep() {
    if (sweepTimer !== null) { return; }
    sweepTimer = setTimeout(function () {
      sweepTimer = null;
      sweepStillThere();
    }, 250);
  }

  try {
    document.addEventListener('yt-navigate-finish', scheduleSweep, true);
    document.addEventListener('yt-page-data-updated', scheduleSweep, true);
    if (typeof MutationObserver === 'function') {
      new MutationObserver(scheduleSweep).observe(document.documentElement || document, { childList: true, subtree: true });
    }
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', scheduleSweep, true);
    } else {
      scheduleSweep();
    }
    setInterval(sweepStillThere, 1500);
  } catch (e) {
    log('warn', 'observer failed: ' + e);
  }

  post({ type: 'scriptInstalled', script: SCRIPT, version: VERSION });
})();
