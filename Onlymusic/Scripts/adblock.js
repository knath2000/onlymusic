// Onlymusic — adblock.js (forked from Onlyu's adblock.js; same three layers, YouTube Music additions)
// Injection: document start, all frames, page world.
// Spec: docs/USERSCRIPTS.md §1.
//
// Goal: YouTube's player never sees an ad to play, and enforcement prompts do not block
// playback. Three layers:
//   1. Response pruning: hook fetch / XHR / JSON.parse / ytInitialPlayerResponse /
//      ytInitialData and remove ad keys before the player reads them.
//   2. Enforcement handling: remove the "Ad blockers violate YouTube's Terms of Service"
//      modal, "Experiencing interruptions?" prompts, and auto-continue the
//      "Video paused. Still watching?" dialog.
//   3. Stats: post prune/dismiss counters over the `onlymusic` bridge (throttled).
//
// All key/selector tables live at the top of this file so YouTube changes are a small edit.
(function () {
  'use strict';

  var VERSION = '0.5.0';

  function post(payload) {
    try {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.onlymusic) { handlers.onlymusic.postMessage(payload); }
    } catch (e) { /* bridge unavailable: never break the page */ }
  }

  function log(level, message) {
    post({ type: 'log', script: 'adblock', level: level, message: String(message).slice(0, 500) });
  }

  if (window.__onlymusicAds) { return; }

  var state = { version: VERSION, pruned: 0, blocked: 0, dismissed: 0, ssai: false, adVideos: [] };
  window.__onlymusicAds = state;

  var HOST_RE = /(^|\.)youtube\.com$|(^|\.)youtube-nocookie\.com$|^youtu\.be$/;
  function onYouTubeHost() {
    try { return HOST_RE.test(location.hostname); } catch (e) { return false; }
  }

  // The module installs in every frame (so diagnostics show it), but only acts on YouTube.
  if (!onYouTubeHost()) {
    post({ type: 'scriptInstalled', script: 'adblock', version: VERSION });
    return;
  }

  // ===========================================================================
  // Key / selector tables — edit here when YouTube changes its payloads.
  // Spec: docs/USERSCRIPTS.md §1.2–§1.4.
  // ===========================================================================

  // Removed from player responses.
  var PLAYER_AD_KEYS = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams'];
  // The ones that list actual ads; empty lists are not ads.
  var AD_LIST_KEYS = ['adPlacements', 'playerAds', 'adSlots'];

  // Removed anywhere inside feed / search / next / browse responses.
  // The first ten are from the documented table; the rest are candidates to verify on device.
  var FEED_AD_RENDERER_KEYS = [
    'adSlotRenderer',
    'promotedSparklesWebRenderer',
    'promotedSparklesTextSearchRenderer',
    'promotedVideoRenderer',
    'compactPromotedVideoRenderer',
    'displayAdRenderer',
    'companionAdRenderer',
    'carouselAdRenderer',
    'brandVideoSingletonRenderer',
    'brandVideoShelfRenderer',
    'statementBannerRenderer',
    'feedAdViewModel',
    'searchPyvRenderer',
    // YouTube Music promo renderers seen in the 2026-12 ytmusicweb bundle. Candidates to
    // verify on device (docs/RESEARCH.md); removing a promo node never affects playback.
    'backgroundPromoRenderer',
    'headerPromoRenderer',
    'mealbarPromoRenderer',
    'promoRenderer'
  ];

  // Fast pre-check: only parse/prune JSON text that mentions an ad key at all.
  var MARKER_RE = new RegExp(
    '"(' + PLAYER_AD_KEYS.concat(FEED_AD_RENDERER_KEYS).concat(['upsellDialogRenderer', 'serverStitchedAd']).join('|') + ')"'
  );

  // InnerTube endpoints whose responses may carry player/feed ads.
  var ENDPOINT_RE = /\/youtubei\/v1\/(player|next|browse|search|reel|guide)\b/;

  var ENFORCEMENT_SELECTOR = 'ytd-enforcement-message-view-model, ytmusic-enforcement-message-view-model';

  // Text prompts are searched inside these containers only (never the whole page).
  var PROMPT_SELECTOR = [
    'tp-yt-paper-dialog',
    'ytd-mealbar-promo-renderer',
    'ytm-mealbar-promo-renderer',
    'ytm-promo-shelf-renderer',
    // YouTube Music
    'ytmusic-mealbar-promo-renderer',
    'ytmusic-promo-shelf-renderer',
    'ytmusic-popup-container tp-yt-paper-dialog'
  ].join(', ');

  var PROMPT_TEXT_RE = /Experiencing interruptions|Ad blockers? (are|is) (not allowed|violat)|violate YouTube'?s Terms of Service/i;

  // "Video paused. Still watching?" confirm dialog.
  var CONFIRM_DIALOG_SELECTOR = 'yt-confirm-dialog-renderer, ytd-confirm-dialog-renderer';
  var AFFIRMATIVE_LABEL_RE = /^\s*(yes|continue|continue watching|keep watching)\s*$/i;
  // Only the idle check is auto-answered; any other confirm dialog is the user's to decide.
  var IDLE_PROMPT_RE = /still (watching|listening|there|here)|are you (still )?there|video paused/i;
  var IS_MUSIC_HOST = false;
  try { IS_MUSIC_HOST = /(^|\.)music\.youtube\.com$/.test(location.hostname); } catch (e) {}

  var MAX_PRUNE_NODES = 200000;

  // ===========================================================================
  // Stats (leading + trailing throttle, at most one message per 1.2 s)
  // ===========================================================================

  var statsCoolingDown = false;
  var statsPending = false;

  function reportStats() {
    if (statsCoolingDown) {
      statsPending = true;
      return;
    }
    statsCoolingDown = true;
    statsPending = false;
    post({
      type: 'stats',
      script: 'adblock',
      pruned: state.pruned,
      blocked: state.blocked,
      dismissed: state.dismissed,
      ssai: state.ssai
    });
    setTimeout(function () {
      statsCoolingDown = false;
      if (statsPending) { reportStats(); }
    }, 1200);
  }

  // `pruned` = responses with at least one ad key removed; `blocked` = keys removed in total.
  function markPruned(removedKeys) {
    if (removedKeys <= 0) { return; }
    state.pruned += 1;
    state.blocked += removedKeys;
    reportStats();
  }

  // ===========================================================================
  // 1. Response pruning
  // ===========================================================================

  var nativeParse = JSON.parse;

  function hasOwn(object, key) {
    return Object.prototype.hasOwnProperty.call(object, key);
  }

  /** Remembers which videos' player responses came with ads (read by music.js streamProbe). */
  function noteAds(node) {
    var id = node.videoDetails && node.videoDetails.videoId;
    if (!id || state.adVideos.indexOf(id) >= 0) { return; }
    for (var i = 0; i < AD_LIST_KEYS.length; i++) {
      var list = node[AD_LIST_KEYS[i]];
      if (list && list.length > 0) {
        state.adVideos.push(id);
        if (state.adVideos.length > 20) { state.adVideos.shift(); }
        return;
      }
    }
  }

  /**
   * Walks a parsed response and deletes ad keys in place.
   * Returns the number of keys removed. Iterative (explicit stack) to survive deep payloads.
   */
  function pruneInPlace(root) {
    var removed = 0;
    var stack = [root];
    var visited = 0;

    while (stack.length > 0 && visited < MAX_PRUNE_NODES) {
      visited += 1;
      var node = stack.pop();
      if (!node || typeof node !== 'object') { continue; }

      if (Array.isArray(node)) {
        for (var i = 0; i < node.length; i++) {
          var item = node[i];
          if (item && typeof item === 'object') { stack.push(item); }
        }
        continue;
      }

      noteAds(node);
      for (var p = 0; p < PLAYER_AD_KEYS.length; p++) {
        var playerKey = PLAYER_AD_KEYS[p];
        if (hasOwn(node, playerKey)) {
          try { delete node[playerKey]; removed += 1; } catch (e) { /* frozen */ }
        }
      }

      if (node.auxiliaryUi && node.auxiliaryUi.messageRenderers &&
          typeof node.auxiliaryUi.messageRenderers === 'object' &&
          hasOwn(node.auxiliaryUi.messageRenderers, 'upsellDialogRenderer')) {
        try { delete node.auxiliaryUi.messageRenderers.upsellDialogRenderer; removed += 1; } catch (e) {}
      }

      for (var f = 0; f < FEED_AD_RENDERER_KEYS.length; f++) {
        var feedKey = FEED_AD_RENDERER_KEYS[f];
        if (hasOwn(node, feedKey)) {
          try { delete node[feedKey]; removed += 1; } catch (e) {}
        }
      }

      // Server-stitched ads cannot be removed; only record that we saw one.
      if (!state.ssai) {
        if (node.serverStitchedAd || (node.streamingData && node.streamingData.serverStitchedAd)) {
          state.ssai = true;
        }
      }

      for (var key in node) {
        if (!hasOwn(node, key)) { continue; }
        var value = node[key];
        if (value && typeof value === 'object') { stack.push(value); }
      }
    }

    return removed;
  }

  /** Prunes a JSON string. Returns `{ text, removed }` or `null` when nothing changed. */
  function pruneJSONText(text) {
    if (typeof text !== 'string' || !MARKER_RE.test(text)) { return null; }
    var data;
    try { data = nativeParse(text); } catch (e) { return null; }
    if (!data || typeof data !== 'object') { return null; }
    var removed = pruneInPlace(data);
    if (removed === 0) { return null; }
    try { return { text: JSON.stringify(data), removed: removed }; } catch (e) { return null; }
  }

  // --- fetch -----------------------------------------------------------------

  function installFetchHook() {
    var nativeFetch = window.fetch;
    if (typeof nativeFetch !== 'function') { return; }

    window.fetch = function (input, init) {
      var url = '';
      try {
        url = typeof input === 'string' ? input : ((input && input.url) || '');
      } catch (e) {}

      var promise = nativeFetch.apply(this, arguments);
      if (!ENDPOINT_RE.test(url)) { return promise; }

      return promise.then(function (response) {
        try {
          if (!response || !response.ok) { return response; }
          var contentType = response.headers && response.headers.get
            ? (response.headers.get('content-type') || '')
            : '';
          if (contentType && contentType.indexOf('json') === -1) { return response; }

          return response.clone().text().then(function (text) {
            var pruned = pruneJSONText(text);
            if (!pruned) { return response; }

            var headers = new Headers(response.headers);
            // The body length/encoding changed; never forward the original values.
            headers.delete('content-length');
            headers.delete('content-encoding');

            var replacement = new Response(pruned.text, {
              status: response.status,
              statusText: response.statusText,
              headers: headers
            });
            try { Object.defineProperty(replacement, 'url', { value: response.url }); } catch (e) {}

            markPruned(pruned.removed);
            return replacement;
          }).catch(function () { return response; });
        } catch (e) {
          return response;
        }
      });
    };
  }

  // --- XMLHttpRequest (legacy fallback) ---------------------------------------

  function installXHRHook() {
    var XHR = window.XMLHttpRequest;
    if (!XHR || !XHR.prototype) { return; }
    var nativeOpen = XHR.prototype.open;
    var nativeSend = XHR.prototype.send;

    XHR.prototype.open = function (method, url) {
      try { this.__onlymusicUrl = String(url); } catch (e) {}
      return nativeOpen.apply(this, arguments);
    };

    XHR.prototype.send = function () {
      var xhr = this;
      try {
        if (ENDPOINT_RE.test(xhr.__onlymusicUrl || '')) {
          xhr.addEventListener('load', function () {
            try {
              var type = xhr.responseType || '';
              if (type === 'json') {
                if (xhr.response && typeof xhr.response === 'object') {
                  markPruned(pruneInPlace(xhr.response));
                }
                return;
              }
              if (type !== '' && type !== 'text') { return; }
              var pruned = pruneJSONText(xhr.responseText);
              if (!pruned) { return; }
              // responseText/response are read-only accessors on the prototype: shadow them on
              // the instance. If WebKit refuses, the page sees the unpruned body (graceful).
              try { Object.defineProperty(xhr, 'responseText', { value: pruned.text, configurable: true }); } catch (e) {}
              try { Object.defineProperty(xhr, 'response', { value: pruned.text, configurable: true }); } catch (e) {}
              markPruned(pruned.removed);
            } catch (e) {}
          }, true);
        }
      } catch (e) {}
      return nativeSend.apply(this, arguments);
    };
  }

  // --- JSON.parse ------------------------------------------------------------

  function installJSONParseHook() {
    JSON.parse = function (text, reviver) {
      var result = nativeParse.apply(this, arguments);
      try {
        if (typeof text === 'string' && MARKER_RE.test(text) && result && typeof result === 'object') {
          markPruned(pruneInPlace(result));
        }
      } catch (e) {}
      return result;
    };
  }

  // --- ytInitialPlayerResponse / ytInitialData --------------------------------

  function hookInitialProperty(name) {
    try {
      var value = window[name];
      Object.defineProperty(window, name, {
        configurable: true,
        enumerable: true,
        get: function () { return value; },
        set: function (next) {
          try {
            if (next && typeof next === 'object') {
              markPruned(pruneInPlace(next));
            }
          } catch (e) {}
          value = next;
        }
      });
    } catch (e) {
      log('warn', 'could not hook ' + name + ': ' + e);
    }
  }

  // ===========================================================================
  // 2. Enforcement dialogs and "still watching?" prompts
  // ===========================================================================

  var lastPlayAt = 0;
  var lastPromptSweep = 0;

  function currentVideo() {
    return document.querySelector('video.html5-main-video') || document.querySelector('video');
  }

  function resumeIfRecentlyPlaying(maxAgeMs) {
    try {
      var video = currentVideo();
      if (!video || !video.paused || video.ended) { return; }
      if (Date.now() - lastPlayAt > maxAgeMs) { return; }
      var promise = video.play();
      if (promise && promise.catch) { promise.catch(function () {}); }
    } catch (e) {}
  }

  function removeNode(node) {
    try { node.remove(); return true; } catch (e) {}
    try { if (node.parentNode) { node.parentNode.removeChild(node); return true; } } catch (e) {}
    return false;
  }

  /** The removable dialog around a matched prompt; never the permanent popup container. */
  function dialogContainerFor(node) {
    try {
      var dialog = node.closest('tp-yt-paper-dialog, dialog');
      if (dialog) { return dialog; }
    } catch (e) {}
    return node;
  }

  /** "Ad blockers violate YouTube's Terms of Service" modal. */
  function sweepEnforcement() {
    var nodes = document.querySelectorAll(ENFORCEMENT_SELECTOR);
    if (!nodes.length) { return; }
    var handled = 0;
    for (var i = 0; i < nodes.length; i++) {
      if (removeNode(dialogContainerFor(nodes[i]))) { handled += 1; }
    }
    if (handled > 0) {
      state.dismissed += handled;
      reportStats();
      log('info', 'dismissed ad-block enforcement dialog');
      resumeIfRecentlyPlaying(60000);
    }
  }

  /** "Experiencing interruptions?" and similar anti-adblock prompts. */
  function sweepPrompts() {
    var now = Date.now();
    if (now - lastPromptSweep < 1000) { return; }
    lastPromptSweep = now;

    var nodes = document.querySelectorAll(PROMPT_SELECTOR);
    var handled = 0;
    for (var i = 0; i < nodes.length && i < 40; i++) {
      var node = nodes[i];
      try {
        if (!node || !node.isConnected) { continue; }
        var text = node.textContent || '';
        if (text.length > 4000 || !PROMPT_TEXT_RE.test(text)) { continue; }
        if (removeNode(dialogContainerFor(node))) { handled += 1; }
      } catch (e) {}
    }
    if (handled > 0) {
      state.dismissed += handled;
      reportStats();
      log('info', 'dismissed YouTube interruption prompt');
      resumeIfRecentlyPlaying(60000);
    }
  }

  /** "Video paused. Still watching?" — click the affirmative button so YouTube's state stays consistent. */
  function sweepConfirmDialogs() {
    if (IS_MUSIC_HOST) { return; } // music.js owns idle prompts there
    var dialogs = document.querySelectorAll(CONFIRM_DIALOG_SELECTOR);
    if (!dialogs.length) { return; }
    var handled = 0;
    for (var i = 0; i < dialogs.length; i++) {
      var dialog = dialogs[i];
      if (!dialog || dialog.__onlymusicHandled) { continue; }
      if (!IDLE_PROMPT_RE.test(dialog.textContent || '')) { continue; }
      dialog.__onlymusicHandled = true;

      var buttons = dialog.querySelectorAll('button, tp-yt-paper-button, yt-button-shape button, [role="button"]');
      for (var b = 0; b < buttons.length; b++) {
        var text = (buttons[b].textContent || '').trim();
        var aria = buttons[b].getAttribute ? (buttons[b].getAttribute('aria-label') || '') : '';
        if (AFFIRMATIVE_LABEL_RE.test(text) || AFFIRMATIVE_LABEL_RE.test(aria)) {
          try { buttons[b].click(); handled += 1; break; } catch (e) {}
        }
      }
    }
    if (handled > 0) {
      // Counted as dismissed for stats; this is YouTube's idle check, not an ad.
      state.dismissed += handled;
      reportStats();
      log('debug', 'auto-continued "still watching?" prompt');
      resumeIfRecentlyPlaying(15000);
    }
  }

  // ===========================================================================
  // Boot
  // ===========================================================================

  try { installFetchHook(); } catch (e) { log('warn', 'fetch hook failed: ' + e); }
  try { installXHRHook(); } catch (e) { log('warn', 'xhr hook failed: ' + e); }
  try { installJSONParseHook(); } catch (e) { log('warn', 'JSON.parse hook failed: ' + e); }
  hookInitialProperty('ytInitialPlayerResponse');
  hookInitialProperty('ytInitialData');

  try {
    document.addEventListener('play', function (event) {
      var target = event && event.target;
      if (target && target.tagName === 'VIDEO') { lastPlayAt = Date.now(); }
    }, true);
  } catch (e) {}

  var sweepScheduled = false;
  function scheduleSweep() {
    if (sweepScheduled) { return; }
    sweepScheduled = true;
    setTimeout(function () {
      sweepScheduled = false;
      if (!document.body) { return; }
      try { sweepEnforcement(); } catch (e) {}
      try { sweepConfirmDialogs(); } catch (e) {}
      try { sweepPrompts(); } catch (e) {}
    }, 300);
  }

  try {
    document.addEventListener('yt-navigate-finish', scheduleSweep, true);
    document.addEventListener('yt-page-data-updated', scheduleSweep, true);
    if (typeof MutationObserver === 'function') {
      new MutationObserver(scheduleSweep).observe(document, { childList: true, subtree: true });
    }
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', scheduleSweep, true);
    } else {
      scheduleSweep();
    }
  } catch (e) {
    log('warn', 'dialog observer failed: ' + e);
  }

  post({ type: 'scriptInstalled', script: 'adblock', version: VERSION });
})();
