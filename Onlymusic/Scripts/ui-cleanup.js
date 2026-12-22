// Onlymusic — ui-cleanup.js
// Injection: document end, all frames, page world.
// Spec: docs/USERSCRIPTS.md §4.
//
// YouTube Music's mobile web app shows a few things that only make sense in a normal browser:
//   - promo renderers ("Get YouTube Music Premium" mealbars / background promos / sign-in promos)
//   - "Open in app" / "Get the app" buttons that try to hand off to the native app
//   - leftover ad containers if the response pruning missed one
//
// CSS hiding is deliberately conservative: an unknown selector is harmless, and text-based
// hiding only marks small buttons/links whose whole label matches — never content lists.
(function () {
  'use strict';

  var VERSION = '0.1.0';

  function post(payload) {
    try {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.onlymusic) { handlers.onlymusic.postMessage(payload); }
    } catch (e) { /* bridge unavailable: never break the page */ }
  }

  function log(level, message) {
    post({ type: 'log', script: 'ui-cleanup', level: level, message: String(message).slice(0, 500) });
  }

  if (window.__onlymusicCleanup) { return; }
  window.__onlymusicCleanup = { version: VERSION };

  var STYLE_ID = 'onlymusic-cleanup-style';
  var HIDDEN_ATTR = 'data-onlymusic-hidden';

  // Hide rules only. YouTube Music custom elements observed in the 2026-12 web build bundle;
  // verify and prune on device with Safari Web Inspector (docs/SETUP.md#debugging-with-web-inspector).
  var HIDE_SELECTORS = [
    /* Promo / upsell renderers */
    'ytmusic-background-promo-renderer',
    'ytmusic-mealbar-promo-renderer',
    'ytmusic-guide-signin-promo-renderer',
    'ytmusic-banner-promo-renderer',
    'ytmusic-promo-shelf-renderer',
    'ytmusic-statement-banner-renderer',
    /* "Open in app" / install banners */
    'ytmusic-smart-app-banner',
    'ytmusic-smart-app-banner-renderer',
    'ytmusic-app-install-banner',
    'ytmusic-app-promo-renderer',
    /* Leftover ad containers (backup to adblock.js response pruning) */
    'ytmusic-ad-slot-renderer',
    'ytmusic-display-ad-renderer',
    'ytmusic-promoted-video-renderer',
    'ytmusic-companion-slot-renderer'
  ];
  var HIDE_CSS = HIDE_SELECTORS.join(', ') + ', [' + HIDDEN_ATTR + '="1"] { display: none !important; }';

  // The native shell forces dark appearance, so prefers-color-scheme is already dark. This
  // closes the gap for YouTube Music's web components, which key off <html dark>.
  var DARK_CSS = 'html { color-scheme: dark !important; }';

  function isMusicHost() {
    var host = location.hostname;
    return host === 'music.youtube.com';
  }

  function installStyle() {
    if (document.getElementById(STYLE_ID)) { return; }
    var style = document.createElement('style');
    style.id = STYLE_ID;
    style.textContent = HIDE_CSS + '\n' + DARK_CSS;
    (document.head || document.documentElement).appendChild(style);
  }

  function applyDark() {
    try {
      if (!document.documentElement.hasAttribute('dark')) {
        document.documentElement.setAttribute('dark', '');
      }
    } catch (e) {}
  }

  // Whole-label matches only. A song or playlist called "Open in app" would match the first
  // group; the second group is limited to short CTA labels, so the risk is negligible.
  var OPEN_APP_RE = /^\s*(open in (the )?(app|youtube music( app)?)|open (the )?app|get (the )?(app|youtube music app)|get youtube music|install (the )?app)\s*$/i;
  var UPSELL_RE = /^\s*(get|try|upgrade to|join) (youtube )?music premium\s*$/i;

  function hideByLabel() {
    var candidates;
    try {
      candidates = document.querySelectorAll('a, button, tp-yt-paper-button, yt-button-shape button, ytmusic-guide-entry-renderer, ytmusic-button-renderer');
    } catch (e) { return; }
    for (var i = 0; i < candidates.length && i < 400; i++) {
      var node = candidates[i];
      try {
        if (!node || !node.isConnected || node.getAttribute(HIDDEN_ATTR) === '1') { continue; }
        var text = (node.textContent || '').replace(/\s+/g, ' ').trim();
        var aria = (node.getAttribute('aria-label') || '').trim();
        if (text.length > 80) { continue; }
        if (OPEN_APP_RE.test(text) || OPEN_APP_RE.test(aria) || UPSELL_RE.test(text) || UPSELL_RE.test(aria)) {
          node.setAttribute(HIDDEN_ATTR, '1');
        }
      } catch (e) {}
    }
  }

  var sweepTimer = null;
  var lastSweepAt = 0;

  function sweep() {
    sweepTimer = null;
    var now = Date.now();
    if (now - lastSweepAt < 800) {
      sweepTimer = setTimeout(sweep, 800 - (now - lastSweepAt));
      return;
    }
    lastSweepAt = now;
    try { hideByLabel(); } catch (e) {}
  }

  function scheduleSweep() {
    if (sweepTimer !== null) { return; }
    sweepTimer = setTimeout(sweep, 250);
  }

  function apply() {
    if (!isMusicHost()) { return; }
    installStyle();
    applyDark();
    scheduleSweep();
  }

  apply();

  if (isMusicHost()) {
    document.addEventListener('yt-navigate-finish', apply, true);
    document.addEventListener('yt-page-data-updated', apply, true);
    document.addEventListener('ytmusic-app-layout-ready', apply, true);
    try {
      var root = document.documentElement || document;
      var observer = new MutationObserver(function () {
        applyDark();
        scheduleSweep();
      });
      observer.observe(root, { attributes: true, attributeFilter: ['dark'] });
      observer.observe(root, { childList: true, subtree: true });
    } catch (e) {
      log('warn', 'observer failed: ' + e);
    }
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', apply, true);
    } else {
      apply();
    }
  }

  post({ type: 'scriptInstalled', script: 'ui-cleanup', version: VERSION });
})();
