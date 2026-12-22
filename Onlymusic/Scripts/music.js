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
(function () {
  'use strict';

  var VERSION = '0.1.0';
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

  var api = window.__onlymusic = { version: VERSION, ready: false };
  window.__onlymusicReady = false;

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

  function callApi(names, args) {
    var p = playerApi();
    if (!p) { return false; }
    for (var i = 0; i < names.length; i++) {
      try {
        if (typeof p[names[i]] === 'function') {
          p[names[i]].apply(p, args || []);
          api.ready = true;
          window.__onlymusicReady = true;
          return true;
        }
      } catch (e) { /* try the next API name */ }
    }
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

  // Lock-screen remote next/previous (WebFallbackRemoteControl -> here).
  api.remoteNext = function () {
    var ok = api.next();
    if (ok) { log('info', 'remote next'); }
    return ok;
  };
  api.remotePrevious = function () {
    var ok = api.previous();
    if (ok) { log('info', 'remote previous'); }
    return ok;
  };

  // ===========================================================================
  // "Are you there?" / still-listening prompts
  // ===========================================================================

  var AFFIRMATIVE_RE = /^\s*(yes|i'?m still (here|listening)|i am still (here|listening)|still (here|listening)|continue|continue listening|keep listening|play|ok)\s*$/i;

  /**
   * YouTube Music pauses long sessions with an "Are you there?" dialog
   * (`ytmusic-you-there-renderer`). Its affirmative button keeps the session alive. Generic
   * `yt-confirm-dialog-renderer` prompts ("Still listening?") are handled the same way.
   * Only buttons whose whole label matches are clicked, never arbitrary dialogs.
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
        var buttons = dialog.querySelectorAll('button, tp-yt-paper-button, yt-button-shape button, [role="button"]');
        for (var b = 0; b < buttons.length; b++) {
          var label = ((buttons[b].textContent || '') + ' ' + (buttons[b].getAttribute('aria-label') || '')).trim();
          if (AFFIRMATIVE_RE.test(label) || /\byes\b/i.test(buttons[b].getAttribute('aria-label') || '')) {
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
  function reportState(force) {
    var s = state();
    var event = '';
    var key = s.videoId + '|' + (s.playing ? '1' : '0') + '|' + s.title;
    if (!force && key === lastReported) { return; }
    var hadPrevious = !!lastReported;
    if (hadPrevious) {
      var prev = lastReported.split('|');
      if (prev[0] !== s.videoId) { event = 'videoChanged'; }
      else if (prev[1] !== (s.playing ? '1' : '0')) { event = s.playing ? 'playing' : 'paused'; }
    }
    lastReported = key;
    if (event === '' && !hadPrevious && s.videoId) { event = 'videoChanged'; }
    if (!event) { return; }
    post({
      type: 'player',
      event: event,
      videoId: s.videoId,
      title: s.title,
      artist: s.artist,
      currentTime: s.currentTime,
      duration: s.duration,
      rate: s.rate
    });
    if (event === 'videoChanged') {
      log('debug', 'track: "' + s.title.slice(0, 60) + '" / ' + s.artist.slice(0, 40) + ' api=' + (s.hasPlayerApi ? 1 : 0));
    }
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
