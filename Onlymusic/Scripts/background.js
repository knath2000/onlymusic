// Onlymusic — background.js
// Injection: document start, all frames, page world.
// Spec: docs/USERSCRIPTS.md §2.
//
// Goal: YouTube's page keeps playing when the app is backgrounded or the screen locks.
//   1. Visibility spoof: the page always believes it is visible and focused.
//   2. Background cycle: Swift calls leaveForeground() from willResignActiveNotification —
//      while the video is still on screen — which snapshots whether it was playing.
//   3. Transition window: for 3 s before/after leaving the foreground, a pause is treated as the
//      system / page reacting to the app leaving and is undone by three independent paths:
//        a) the pause event listener (immediate),
//        b) a page-side interval started by leaveForeground() (every 250 ms),
//        c) native resume() calls from BackgroundPlaybackKeeper (immediate, then every 250 ms).
//      A pause after the window (e.g. from the lock screen later on) is respected.
//   4. Returning to the app: a pause landing just before enterForeground() (the Now Playing /
//      Dynamic Island tap pauses media as the app activates) is undone if the video was
//      playing in the background; a pause made earlier is respected.
//   5. Native API on window.__onlymusicBg: leaveForeground(), enterForeground(), resume(),
//      isPlaying(), setInterruptionActive(b), resumeAfterInterruption(), outputLost(),
//      remotePause(), remotePlay(), remoteToggle(), remoteSeek(t), remoteSkip(),
//      hasTrack(), shouldBePlaying().
//   6. Real pauses always win (v0.6.0): a tap on the page, a lock-screen press, headphones
//      removed or an audio interruption are never undone by the transition paths.
(function () {
  'use strict';

  var VERSION = '0.6.0';

  function post(payload) {
    try {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.onlymusic) { handlers.onlymusic.postMessage(payload); }
    } catch (e) { /* bridge unavailable: never break the page */ }
  }

  function log(level, message) {
    post({ type: 'log', script: 'background', level: level, message: String(message).slice(0, 500) });
  }

  if (window.__onlymusicBg) { return; }

  var HOST_RE = /(^|\.)youtube\.com$|(^|\.)youtube-nocookie\.com$|^youtu\.be$/;
  function onYouTubeHost() {
    try { return HOST_RE.test(location.hostname); } catch (e) { return false; }
  }

  var bg = { version: VERSION };
  window.__onlymusicBg = bg;

  // Passive in non-YouTube frames and in sub-frames: only the top YouTube frame decides
  // playback/visibility, so embeds and iframes cannot fight the main player.
  var isTopFrame = false;
  try { isTopFrame = window.top === window; } catch (e) { isTopFrame = false; }

  if (!onYouTubeHost() || !isTopFrame) {
    post({ type: 'scriptInstalled', script: 'background', version: VERSION });
    return;
  }

  // On device the system transition pause lands within ~60 ms of willResignActive (before or
  // after) on a quick lock / fast swipe. A slow home-indicator swipe can take longer: the
  // system pauses the media when the gesture is recognised and willResignActive reaches the
  // page up to ~1.5 s later (device log 15:29:33: pauseDelta=-1393). So a pause before
  // leaveForeground is the system's transition pause when it is within 1 s unconditionally,
  // or within SLOW_TRANSITION_TOLERANCE_MS and NOT caused by an in-page tap/click/key (the
  // home-indicator swipe is a system gesture and never reaches the page). Anything paused
  // more than 1 s AFTER leaving the foreground is a user pause (Dynamic Island / Control
  // Center / lock screen) and must stick on the first press.
  // Device log 19:42: lock/backgrounding produced system pauses at ~518 ms and ~1521 ms after
  // willResignActive (WebKit pauses again around didEnterBackground / audio interruption).
  // The window must cover those late system pauses, not just the first 1 s.
  var TRANSITION_WINDOW_MS = 3000;             // pauses within 3 s AFTER leaving the foreground are undone
  var TRANSITION_PAUSE_TOLERANCE_MS = 1000;    // a pause within 1 s BEFORE leaveForeground is always the system's pause
  var SLOW_TRANSITION_TOLERANCE_MS = 3500;     // slow swipe: pause may precede willResignActive by up to ~3.5 s
  var USER_INTERACTION_LOOKBACK_MS = 1200;     // an in-page tap/click this close before the pause marks it user-initiated

  // A pause this soon after a click is that click's doing, however close to a lock it lands.
  var CLICK_PAUSE_MS = 300;
  // Pauses up to this long after leaving are replayed at once (device: ~518 and ~1521 ms).
  // Later ones wait for a heal tick so an audio interruption can be reported first.
  var INSTANT_REPLAY_MS = 1600;
  var SETTLE_MS = 250;
  var REPLAY_UNDO_MS = 1000;                // interruption this soon after a replay: pause again
  var INTERRUPTION_LOOKBACK_MS = 2000;      // a non-user pause this recent counts as "was playing"
  var OUTPUT_LOST_MS = 2000;                // pause events this soon after outputLost() are its own

  var lastPauseAt = 0;
  var lastPauseByUser = false;
  var lastInteractionAt = 0;
  var lastClickAt = 0;
  var lastAutoPlayAt = 0;
  var outputLostAt = 0;
  var pausedLate = false;                   // paused after the transition window, not at track end
  var HEAL_INTERVAL_MS = 250;               // page-side self-heal/watchdog cadence during the cycle
  // Device log 19:57 (build 32): after the lock-screen pause the pause-net's play() resolved and
  // video.paused became false, but WebKit's media clock froze (t=11.48 at leave, 13.75 on return
  // 12 s later) and audio stayed silent. Native resume()/self-heal only act on paused=true, so
  // no retry ever ran while the lock-screen Now Playing scrubber kept extrapolating progress from
  // the "playing" state. A stall watchdog now checks that currentTime actually advances while the
  // element reports playing, and kicks it with pause()+play() (play() alone is a no-op when
  // paused is already false). It runs regardless of the 3 s user-pause window because a real user
  // pause flips paused=true, which is handled separately and stays respected.
  var STALL_FREEZE_MS = 900;                // playing flag true but currentTime frozen this long = stall
  var STALL_RETRY_MS = 900;                 // minimum spacing between pause()+play() kicks
  var STALL_WATCH_MS = 8000;                // watch for ghosts / retry kicks this long after leaving
  var STALL_PAUSE_GRACE_MS = 400;           // ignore the pause event generated by our own kick
  var stallLastTime = 0;
  var stallLastProgressAt = 0;
  var stallLastKickAt = 0;
  var internalPauseAt = 0;
  var internalPauseVideo = null;

  // Optional page-side hook for audio-handoff.js (feasibility spike): called on foreground
  // transitions without changing anything if the module is absent.
  function notifyHandoff(method, arg) {
    try {
      var handoff = window.__onlymusicHandoff;
      if (handoff && typeof handoff[method] === 'function') { handoff[method](arg); }
    } catch (e) {
      log('warn', 'handoff hook ' + method + ' failed: ' + e);
    }
  }

  // True while audio-handoff.js (spike) owns the audible playback through its shadow
  // <audio> element. During a handoff the old video resume paths must stand down: the
  // handoff pauses the (muted) video itself and manages the audio element.
  function handoffActive() {
    try {
      var handoff = window.__onlymusicHandoff;
      return !!(handoff && typeof handoff.active === 'function' && handoff.active());
    } catch (e) { return false; }
  }

  function handoffIsPlaying() {
    try {
      var handoff = window.__onlymusicHandoff;
      return !!(handoff && typeof handoff.isPlaying === 'function' && handoff.isPlaying());
    } catch (e) { return false; }
  }

  var inBackgroundCycle = false;
  var hiddenAt = 0;
  var wasPlaying = false;
  var healTimer = null;
  var resumeAttempts = 0;
  // Explicit user pause from the lock screen / Control Center / Dynamic Island (delivered by
  // WebFallbackRemoteControl or the native handoff). A remote command never reaches the page
  // as a touch/click, so it cannot be told apart from the system transition pause by timing;
  // this flag makes the pause-net, self-heal, native resume and return-to-foreground resume
  // respect the user's press immediately, even inside the 3 s transition window (v0.5.2).
  var userPausedInCycle = false;
  var lastRemotePauseAt = 0;
  // True while AVAudioSession reports an interruption (call, Siri, another app). While set,
  // every resume path stands down: video.paused/currentTime are not evidence of audible
  // playback during an interruption. Native clears this when the interruption ends.
  var systemInterrupted = false;

  function currentVideo() {
    return document.querySelector('video.html5-main-video') || document.querySelector('video');
  }

  function isPlaying(video) {
    return !!video && !video.paused && !video.ended;
  }

  function stateText() {
    var video = currentVideo();
    var t = '-';
    try {
      if (video && isFinite(Number(video.currentTime))) { t = Number(video.currentTime).toFixed(2); }
    } catch (e) { t = '-'; }
    var ready = (video && typeof video.readyState === 'number') ? String(video.readyState) : '-';
    return 'video=' + (video ? 'yes' : 'no') +
      ' paused=' + (video ? String(!!video.paused) : '-') +
      ' ended=' + (video ? String(!!video.ended) : '-') +
      ' t=' + t +
      ' ready=' + ready +
      ' cycle=' + String(inBackgroundCycle) +
      ' wasPlaying=' + String(wasPlaying) +
      ' elapsed=' + (hiddenAt ? String(Date.now() - hiddenAt) : '-') +
      ' pauseDelta=' + (lastPauseAt && hiddenAt ? String(lastPauseAt - hiddenAt) : '-');
  }

  function tryPlay(video, source) {
    if (!video || !video.paused || video.ended) { return false; }
    if (source !== 'remote-play' && source !== 'interruption') { lastAutoPlayAt = Date.now(); }
    try {
      var promise = video.play();
      if (promise && typeof promise.then === 'function') {
        promise.then(function () {
          log('info', source + ': play() resolved; ' + stateText());
        }, function (error) {
          var name = (error && error.name) || 'Error';
          var message = (error && error.message) || '';
          log('warn', source + ': play() rejected (' + name + ' ' + message + '); ' + stateText());
        });
      }
      return true;
    } catch (e) {
      log('warn', source + ': play() threw (' + e + ')');
      return false;
    }
  }

  // ===========================================================================
  // 1. Visibility spoof — only if the native properties are configurable.
  // ===========================================================================

  function defineValue(target, prop, value) {
    try {
      var descriptor = Object.getOwnPropertyDescriptor(target, prop);
      if (descriptor && descriptor.configurable === false) { return false; }
      Object.defineProperty(target, prop, { configurable: true, get: function () { return value; } });
      return true;
    } catch (e) {
      return false;
    }
  }

  var proto = null;
  try { proto = Document.prototype; } catch (e) { proto = null; }
  if (proto) {
    defineValue(proto, 'hidden', false);
    defineValue(proto, 'webkitHidden', false);
    defineValue(proto, 'visibilityState', 'visible');
    defineValue(proto, 'webkitVisibilityState', 'visible');
    try {
      Object.defineProperty(proto, 'hasFocus', {
        configurable: true,
        writable: true,
        value: function () { return true; }
      });
    } catch (e) {}
  } else {
    log('warn', 'Document.prototype unavailable; visibility spoof skipped');
  }

  // ===========================================================================
  // 2. Background cycle — snapshot taken while the app is still on screen.
  // ===========================================================================

  function stopHealTimer() {
    if (healTimer !== null) {
      try { clearInterval(healTimer); } catch (e) {}
      healTimer = null;
    }
  }

  function healTick() {
    if (handoffActive()) { return; }
    if (systemInterrupted) { return; }
    if (userPausedInCycle) { stopHealTimer(); return; }
    if (!inBackgroundCycle || !wasPlaying || !hiddenAt) { stopHealTimer(); return; }
    var now = Date.now();
    var elapsed = now - hiddenAt;
    var video = currentVideo();
    if (!video || video.ended) {
      if (elapsed > TRANSITION_WINDOW_MS) { stopHealTimer(); }
      return;
    }
    if (video.paused) {
      // A real pause inside the transition window is the system pausing the media; undo it.
      // A pause after the window is the user's (lock screen / Dynamic Island) and must stick.
      if (elapsed > TRANSITION_WINDOW_MS) { stopHealTimer(); return; }
      if (isSettling(now)) { return; }
      tryPlay(video, 'self-heal');
      return;
    }
    // The element reports playing. Verify the media clock is actually advancing.
    var t = Number(video.currentTime);
    if (!isFinite(t)) {
      if (elapsed > STALL_WATCH_MS) { stopHealTimer(); }
      return;
    }
    if (Math.abs(t - stallLastTime) > 0.05) {
      stallLastTime = t;
      stallLastProgressAt = now;
    }
    var frozenMs = stallLastProgressAt ? now - stallLastProgressAt : 0;
    if (frozenMs >= STALL_FREEZE_MS && now - stallLastKickAt >= STALL_RETRY_MS) {
      if (elapsed >= STALL_WATCH_MS) {
        log('warn', 'stalled playback gave up after ' + String(elapsed) + ' ms (frozen at t=' +
          t.toFixed(2) + '); pausing element so Now Playing matches');
        try { video.pause(); } catch (e) {}
        stopHealTimer();
        return;
      }
      stallLastKickAt = now;
      stallLastProgressAt = now; // require another full freeze interval before the next kick
      kickStalledPlayback(video, frozenMs);
      return;
    }
    if (elapsed > STALL_WATCH_MS) { stopHealTimer(); }
  }

  function kickStalledPlayback(video, frozenMs) {
    var t = '-';
    try { t = Number(video.currentTime).toFixed(2); } catch (e) {}
    var ready = (typeof video.readyState === 'number') ? String(video.readyState) : '-';
    log('warn', 'stalled: video reports playing but currentTime frozen for ' + String(Math.round(frozenMs)) +
      ' ms (t=' + t + ' ready=' + ready + '); pause+play kick');
    pauseInternally(video);
    // Re-issue play on the next task so the pause event from our own pause() drains first
    // (the pause listener ignores it); play() alone on a paused=false element is a no-op.
    setTimeout(function () {
      if (!inBackgroundCycle || !wasPlaying || handoffActive() || userPausedInCycle) { return; }
      if (currentVideo() !== video || !video.paused || video.ended) { return; }
      tryPlay(video, 'stall-kick');
    }, 0);
  }

  /** A late transition pause is left alone briefly in case it is an audio interruption. */
  function isSettling(now) {
    return now - hiddenAt > INSTANT_REPLAY_MS && !!lastPauseAt && now - lastPauseAt < SETTLE_MS;
  }

  /** pause() that the pause listener ignores. */
  function pauseInternally(video) {
    internalPauseAt = Date.now();
    internalPauseVideo = video;
    try { video.pause(); } catch (e) {}
  }

  function startHealTimer() {
    stopHealTimer();
    healTimer = setInterval(healTick, HEAL_INTERVAL_MS);
  }

  /**
   * Called from Swift on willResignActiveNotification. This is the authoritative "was it
   * playing when the user left?" snapshot.
   *
   * Every call opens a FRESH cycle. iOS fires a pause event just before the app's
   * willResignActive handler reaches JavaScript (observed: 41 ms before on a fast swipe,
   * ~1.4 s before on a slow home-indicator swipe), so a system pause that landed a short
   * time before this call is the transition pause, not a user pause. In-app user pauses are
   * recognised by a recent touch/click/key event (see isUserInitiatedPause). Without this a stale cycle opened earlier by a swallowed blur would also make
   * the elapsed-time checks think the transition was over before it began.
   */
  bg.leaveForeground = function () {
    var now = Date.now();
    hiddenAt = now;
    // A call brings its own resign/active pair; a pause pressed during it must survive that.
    if (!systemInterrupted) {
      userPausedInCycle = false;
      lastRemotePauseAt = 0;
    }
    pausedLate = false;
    lastAutoPlayAt = 0;
    var startVideo = currentVideo();
    var startTime = Number(startVideo && startVideo.currentTime);
    stallLastTime = isFinite(startTime) ? startTime : 0;
    stallLastProgressAt = now;
    stallLastKickAt = 0;
    internalPauseAt = 0;
    internalPauseVideo = null;
    wasPlaying = isPlaying(startVideo);
    var transitionPause = !wasPlaying && isTransitionPause(now);
    if (transitionPause) {
      wasPlaying = true;
    }
    inBackgroundCycle = true;
    resumeAttempts = 0;
    if (wasPlaying) { startHealTimer(); } else { stopHealTimer(); }
    log('debug', 'leaveForeground: playing=' + String(wasPlaying) +
      (transitionPause ? ' (system pause ' + String(now - lastPauseAt) + ' ms before resign)' : '') +
      ' ' + stateText());
    notifyHandoff('onLeaveForeground', wasPlaying);
    // Keep the heal timer alive even when a handoff is active: healTick() returns immediately
    // while handoffActive() is true, but if the handoff aborts / never arms (lock race with
    // native player preparation) the timer must still be there to recover the web video.
    return wasPlaying;
  };

  // When the user taps the Now Playing item / Dynamic Island card to return to the app, iOS
  // pauses the media as the app becomes active (device log: pause event ~immediately before
  // didBecomeActive, 3.1 s after backgrounding). A pause that close to returning, while the
  // video was playing in the background, is that transition pause — undo it. A pause made
  // earlier (the user pressed pause on the Lock Screen / Dynamic Island, then opened the app)
  // is older than this tolerance and stays paused.
  var FOREGROUND_PAUSE_TOLERANCE_MS = 500;

  /** Called from Swift when the app becomes active again (or after a transient inactive state). */
  bg.enterForeground = function () {
    var now = Date.now();
    var wasCycle = inBackgroundCycle;
    var wasPlayingInCycle = wasCycle && wasPlaying;
    var video = wasPlayingInCycle ? currentVideo() : null;
    var resumeOnReturn = !!(
      !userPausedInCycle && !systemInterrupted && !lastPauseByUser &&
      video && video.paused && !video.ended &&
      lastPauseAt && now - lastPauseAt <= FOREGROUND_PAUSE_TOLERANCE_MS
    );
    stopHealTimer();
    inBackgroundCycle = false;
    hiddenAt = 0;
    wasPlaying = false;
    if (isPlaying(currentVideo())) { systemInterrupted = false; }
    if (!systemInterrupted) {
      userPausedInCycle = false;
      lastRemotePauseAt = 0;
    }
    pausedLate = false;
    stallLastTime = 0;
    stallLastProgressAt = 0;
    stallLastKickAt = 0;
    internalPauseAt = 0;
    internalPauseVideo = null;
    // Let the handoff unwind/roll back first: it may restore and resume the web video itself,
    // and it may clear its active flag so the final resume below is no longer suppressed.
    notifyHandoff('onEnterForeground', wasPlayingInCycle);
    if (resumeOnReturn && !handoffActive()) {
      var played = tryPlay(video, 'enterForeground');
      log('debug', 'enterForeground: pause ' + String(now - lastPauseAt) + ' ms before return -> ' +
        (played ? 'resuming' : 'not resumed'));
    } else if (wasCycle) {
      log('debug', 'enterForeground: cycle reset');
    }
    return true;
  };

  // In-page user interaction tracking: a tap on YouTube's pause button (or a click / key)
  // fires these; the system home-indicator swipe does not reach the page.
  function noteInteraction() { lastInteractionAt = Date.now(); }
  var INTERACTION_EVENTS = ['touchstart', 'pointerdown', 'mousedown', 'click', 'keydown'];
  for (var n = 0; n < INTERACTION_EVENTS.length; n++) {
    try { document.addEventListener(INTERACTION_EVENTS[n], noteInteraction, true); } catch (e) {}
  }

  try {
    document.addEventListener('click', function () { lastClickAt = Date.now(); }, true);
  } catch (e) {}

  function followsClick(now) {
    return !!lastClickAt && now - lastClickAt >= 0 && now - lastClickAt <= CLICK_PAUSE_MS;
  }

  function isUserInitiatedPause(pauseAt) {
    if (!lastInteractionAt || !pauseAt) { return false; }
    return lastInteractionAt >= pauseAt - USER_INTERACTION_LOOKBACK_MS && lastInteractionAt <= pauseAt + 100;
  }

  /** True when a pause recorded before/at leaveForeground belongs to the app-leave transition. */
  function isTransitionPause(now) {
    if (!lastPauseAt || lastPauseByUser) { return false; }
    var delta = now - lastPauseAt;
    if (delta < 0 || delta > SLOW_TRANSITION_TOLERANCE_MS) { return false; }
    if (delta <= TRANSITION_PAUSE_TOLERANCE_MS) { return true; }
    return !isUserInitiatedPause(lastPauseAt);
  }

  // Swallow lifecycle events before YouTube's listeners see them. Capture phase on window
  // and document; registered at document start, so before any listener YouTube adds later.
  //
  // Swallowed events NEVER open or change a background cycle. WebKit fires blur /
  // visibilitychange while the app is in the FOREGROUND too (e.g. right after returning from
  // another app); letting those open a cycle made a normal foreground pause look like the
  // background transition pause and auto-resume it for 8 s. Only leaveForeground() (native
  // willResignActive) starts a cycle and only enterForeground() (native didBecomeActive) ends it.
  function swallow(event) {
    try { event.stopImmediatePropagation(); } catch (e) {}
  }

  var SWALLOWED_EVENTS = ['visibilitychange', 'webkitvisibilitychange', 'pagehide', 'freeze', 'blur'];
  for (var i = 0; i < SWALLOWED_EVENTS.length; i++) {
    var type = SWALLOWED_EVENTS[i];
    try { window.addEventListener(type, swallow, true); } catch (e) {}
    try { document.addEventListener(type, swallow, true); } catch (e) {}
  }

  // ===========================================================================
  // 3. Pause safety net — if the main video pauses inside the transition window, try to
  //    play it again right away. The self-heal interval and native retries cover the rest.
  // ===========================================================================

  try {
    document.addEventListener('pause', function (event) {
      var target = event && event.target;
      if (!target || target.tagName !== 'VIDEO') { return; }
      if (target !== currentVideo()) { return; }

      if (target === internalPauseVideo && internalPauseAt && Date.now() - internalPauseAt <= STALL_PAUSE_GRACE_MS) {
        internalPauseAt = 0;
        internalPauseVideo = null;
        log('debug', 'stall-kick pause ignored ' + stateText());
        return;
      }

      lastPauseAt = Date.now();
      lastPauseByUser = userPausedInCycle || followsClick(lastPauseAt) ||
        (!!outputLostAt && lastPauseAt - outputLostAt < OUTPUT_LOST_MS);
      if (lastPauseByUser && inBackgroundCycle) { userPausedInCycle = true; }
      if (userPausedInCycle) {
        log('debug', 'pause after remote user pause -> respected ' + stateText());
        stopHealTimer();
        return;
      }
      if (systemInterrupted) {
        log('debug', 'pause during audio interruption -> deferred ' + stateText());
        return;
      }
      if (handoffActive()) {
        log('debug', 'pause during handoff -> ignored by background.js ' + stateText());
        return;
      }
      if (!inBackgroundCycle || !wasPlaying || lastPauseByUser) { return; }
      var elapsed = lastPauseAt - hiddenAt;
      log('debug', 'pause during transition elapsed=' + String(elapsed) + ' ' + stateText());
      if (elapsed > TRANSITION_WINDOW_MS) {
        log('debug', 'pause after transition window -> treated as user pause');
        // Track ends and loading gaps also pause; only a loaded, unfinished track is a real pause.
        if (!target.ended && target.readyState >= 3) { pausedLate = true; }
        stopHealTimer();
        return;
      }

      if (elapsed > INSTANT_REPLAY_MS) {
        log('debug', 'late transition pause -> waiting for the next heal tick');
        return;
      }
      tryPlay(target, 'pause-net');
    }, true);

    document.addEventListener('playing', function (event) {
      var target = event && event.target;
      if (!target || target.tagName !== 'VIDEO' || target !== currentVideo()) { return; }
      pausedLate = false;
      // A tap on play in the page ends any earlier pause or interruption.
      if (lastClickAt && Date.now() - lastClickAt <= USER_INTERACTION_LOOKBACK_MS) {
        userPausedInCycle = false;
        systemInterrupted = false;
        lastPauseByUser = false;
        outputLostAt = 0;
      }
      if (inBackgroundCycle && !userPausedInCycle && !systemInterrupted) { wasPlaying = true; }
    }, true);
  } catch (e) {
    log('warn', 'pause safety net failed: ' + e);
  }

  // ===========================================================================
  // 4. Native API
  // ===========================================================================

  // Lock-screen / Control Center remote commands (v0.5.2). Called by native
  // WebFallbackRemoteControl (web fallback) or NativeAudioHandoff (exclusive handoff). They
  // mark an explicit user intent so the transition-pause logic never overrides a remote press.
  bg.remotePause = function () {
    var video = currentVideo();
    userPausedInCycle = true;
    lastPauseByUser = true;
    lastRemotePauseAt = Date.now();
    stopHealTimer();
    if (!video || video.ended) {
      log('info', 'remote pause -> no active video; explicit user pause recorded');
      return false;
    }
    var wasPlaying = isPlaying(video);
    if (!video.paused) {
      try { video.pause(); } catch (e) {
        log('warn', 'remote pause: video.pause() threw (' + e + ')');
        return false;
      }
    }
    log('info', 'remote pause -> ' + (wasPlaying ? 'paused video' : 'already paused') +
      ' (explicit user pause; transition undo disabled) ' + stateText());
    return true;
  };

  /** music.js's playerApi-first transport; false when it is absent or refused. */
  function transport(method, arg) {
    try {
      var api = window.__onlymusic;
      return !!(api && typeof api[method] === 'function' && api[method](arg));
    } catch (e) { return false; }
  }

  /** Clears every "stay paused" mark: the user asked for audio. */
  function noteUserWantsPlayback() {
    userPausedInCycle = false;
    systemInterrupted = false;
    lastPauseByUser = false;
    lastRemotePauseAt = 0;
    outputLostAt = 0;
    pausedLate = false;
    if (inBackgroundCycle) { wasPlaying = true; }
  }

  bg.remotePlay = function () {
    var video = currentVideo();
    noteUserWantsPlayback();
    var ok = transport('play');
    // playerApi may be missing or slow to act; the element is the fallback.
    if (video && video.paused && !video.ended) { ok = tryPlay(video, 'remote-play') || ok; }
    if (ok) {
      var t = Number(video && video.currentTime);
      stallLastTime = isFinite(t) ? t : 0;
      stallLastProgressAt = Date.now();
      stallLastKickAt = 0;
      if (inBackgroundCycle) { startHealTimer(); }
    }
    log('info', 'remote play -> ' + (ok ? 'play() called' : 'not started') + ' ' + stateText());
    return ok;
  };

  /** Lock-screen next/previous: the user wants the new track to play. */
  bg.remoteSkip = function () {
    noteUserWantsPlayback();
    return true;
  };

  /** Headphones / Bluetooth / car went away: pause and stay paused (never move to the speaker). */
  bg.outputLost = function () {
    outputLostAt = Date.now();
    userPausedInCycle = true;
    lastPauseByUser = true;
    lastPauseAt = outputLostAt;
    stopHealTimer();
    var video = currentVideo();
    if (isPlaying(video)) {
      try { video.pause(); } catch (e) {}
    }
    log('info', 'output lost -> paused ' + stateText());
    return true;
  };

  bg.hasTrack = function () {
    var video = currentVideo();
    return !!video && (video.readyState > 0 || !!video.currentSrc || video.currentTime > 0);
  };

  /** True while background audio is meant to be running (drives the between-tracks guard). */
  bg.shouldBePlaying = function () {
    return inBackgroundCycle && wasPlaying && !userPausedInCycle && !systemInterrupted &&
      !pausedLate && !handoffActive();
  };

  bg.remoteToggle = function () {
    var video = currentVideo();
    if (isPlaying(video)) { return bg.remotePause(); }
    return bg.remotePlay();
  };

  bg.remoteSeek = function (time) {
    var video = currentVideo();
    var target = Number(time);
    if (!video || !isFinite(target) || target < 0) { return false; }
    try {
      if (!transport('seek', target)) { video.currentTime = target; }
      stallLastTime = target;
      stallLastProgressAt = Date.now();
      stallLastKickAt = 0;
      log('info', 'remote seek -> t=' + target.toFixed(2) + ' ' + stateText());
      return true;
    } catch (e) {
      log('warn', 'remote seek threw (' + e + ')');
      return false;
    }
  };

  /**
   * Called from Swift on didEnterBackgroundNotification (immediately, then every 150 ms for
   * about 1 s). Only undoes a pause that belongs to the foreground→background transition;
   * a later user pause is respected.
   * Returns true when a play() call was issued. Every attempt is logged for diagnostics so a
   * failed background resume can be diagnosed from the diagnostics sheet.
   */
  bg.resume = function () {
    resumeAttempts += 1;
    var n = resumeAttempts;
    try {
      var video = currentVideo();
      var status;
      if (handoffActive()) { status = 'skip:handoff-active'; }
      else if (systemInterrupted) { status = 'skip:interrupted'; }
      else if (userPausedInCycle) { status = 'skip:user-paused'; }
      else if (!inBackgroundCycle) { status = 'skip:not-in-cycle'; }
      else if (!wasPlaying) { status = 'skip:not-was-playing'; }
      else if (!hiddenAt || Date.now() - hiddenAt > TRANSITION_WINDOW_MS) { status = 'skip:window-expired'; }
      else if (!video) { status = 'skip:no-video'; }
      else if (video.ended) { status = 'skip:ended'; }
      else if (!video.paused) { status = 'skip:not-paused'; }
      else if (isSettling(Date.now())) { status = 'skip:settling'; }
      else { status = tryPlay(video, 'resume#' + n) ? 'play-called' : 'skip:play-refused'; }

      if (status === 'play-called' || n <= 3 || n % 4 === 0) {
        log('debug', 'resume#' + n + ': ' + status + ' ' + stateText());
      }
      return status === 'play-called';
    } catch (e) {
      log('warn', 'resume#' + n + ': threw (' + e + ')');
      return false;
    }
  };

  /** True while the main video is actively playing (used by Swift at interruption start). */
  bg.isPlaying = function () {
    try {
      if (handoffActive()) { return handoffIsPlaying(); }
      return isPlaying(currentVideo());
    } catch (e) { return false; }
  };

  /**
   * Called by Swift when an AVAudioSession interruption begins/ends. On begin it returns whether
   * playback should come back afterwards: playing now, or paused moments ago by something other
   * than the user (WebKit often pauses before the notification reaches the page).
   */
  bg.setInterruptionActive = function (active) {
    var wasActive = systemInterrupted;
    systemInterrupted = !!active;
    log('debug', 'audio interruption ' + (systemInterrupted ? 'active' : 'ended') + ' -> resume paths ' +
      (systemInterrupted ? 'paused' : 're-enabled') + ' ' + stateText());
    if (!active) { return true; }
    try {
      if (handoffActive()) { return handoffIsPlaying(); }
      var now = Date.now();
      var video = currentVideo();
      if (!video || video.ended || (userPausedInCycle && !wasActive)) { return false; }
      var snapshot = isPlaying(video) ||
        (!!lastPauseAt && !lastPauseByUser && now - lastPauseAt < INTERRUPTION_LOOKBACK_MS);
      if (isPlaying(video) && lastAutoPlayAt && now - lastAutoPlayAt < REPLAY_UNDO_MS) {
        log('info', 'interruption right after an automatic replay -> pausing again');
        pauseInternally(video);
      }
      return snapshot;
    } catch (e) { return false; }
  };

  /**
   * Called from Swift after an audio-session interruption ends with `.shouldResume`,
   * and only if setInterruptionActive(true) reported playback.
   */
  bg.resumeAfterInterruption = function () {
    try {
      systemInterrupted = false;
      if (userPausedInCycle || handoffActive()) { return false; }
      var video = currentVideo();
      if (!video || isPlaying(video) || video.ended) { return false; }
      return tryPlay(video, 'interruption');
    } catch (e) {
      return false;
    }
  };

  post({ type: 'scriptInstalled', script: 'background', version: VERSION });
})();
