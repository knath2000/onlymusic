import AVFoundation
import UIKit
import WebKit

/// Keeps the web view's audio playing while Onlymusic is in the background.
///
/// WebKit pauses or suspends web content when the app leaves the foreground. This keeper:
///  - on `willResignActive` (app still on screen) tells `background.js` to snapshot whether
///    the video was playing, and installs the lock-screen controls if a track is loaded;
///  - on `didEnterBackground` takes a background task and calls `__onlymusicBg.resume()`
///    immediately and then every 150 ms for about 3 s. It never touches the audio session
///    there: changing it during the lock transition causes an audible gap;
///  - on `didBecomeActive` ends the background cycle. The session is released only after a
///    real trip to the background and 10 s with nothing playing;
///  - reports audio interruptions and lost outputs (headphones removed) to the page, so that
///    neither is undone by the transition paths.
///
/// Page calls are asynchronous. `transition` drops results that a newer resign/active event
/// made stale, and interruption work is chained so `.ended` cannot overtake `.began`.
@MainActor
final class BackgroundPlaybackKeeper {
    private static let leaveForegroundJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.leaveForeground && window.__onlymusicBg.leaveForeground());}catch(e){return false;}})()"
    private static let enterForegroundJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.enterForeground && window.__onlymusicBg.enterForeground());}catch(e){return false;}})()"
    private static let resumeJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.resume && window.__onlymusicBg.resume());}catch(e){return false;}})()"
    private static let isPlayingJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.isPlaying && window.__onlymusicBg.isPlaying());}catch(e){return false;}})()"
    private static let resumeAfterInterruptionJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.resumeAfterInterruption && window.__onlymusicBg.resumeAfterInterruption());}catch(e){return false;}})()"
    private static let hasTrackJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.hasTrack && window.__onlymusicBg.hasTrack());}catch(e){return false;}})()"
    private static let shouldBePlayingJS = "(function(){try{var b=window.__onlymusicBg;return !!(b&&((b.isPlaying&&b.isPlaying())||(b.shouldBePlaying&&b.shouldBePlaying())));}catch(e){return false;}})()"
    private static let outputLostJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.outputLost && window.__onlymusicBg.outputLost());}catch(e){return false;}})()"
    /// Seconds of silence after returning to the app before the audio session is released.
    private static let idleDeactivateSeconds = 10
    private static let setInterruptionActiveJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.setInterruptionActive && window.__onlymusicBg.setInterruptionActive(true));}catch(e){return false;}})()"
    private static let clearInterruptionActiveJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.setInterruptionActive && window.__onlymusicBg.setInterruptionActive(false));}catch(e){return false;}})()"

    /// Background resume cadence: one attempt immediately on `didEnterBackground`, then one
    /// every 150 ms until the 1 s transition window in background.js has passed. Keeping this
    /// window short means a pause from Dynamic Island / Control Center right after
    /// backgrounding is respected on the first press.
    /// Covers the extended 3 s transition window in background.js (system pauses can land
    /// ~1.5 s after willResignActive as WebKit enters the background).
    private static let resumeInterval: Duration = .milliseconds(150)
    private static let resumeAttempts = 20

    /// How long the background task is held after backgrounding (independent of the 1 s resume
    /// window). Ending the task ~1 s after backgrounding let iOS suspend the app before
    /// WebKit's background audio was established: the video stayed `paused=false` in JS (so
    /// resume attempts reported success) while audio went silent. Holding the task for the
    /// whole ~30 s the system grants gives background audio time to take over; after that the
    /// `audio` background mode keeps the app running while media plays. The task is ended as
    /// soon as the app returns to the foreground, or by the expiration handler.
    private static let backgroundTaskTimeLimitSeconds = 28

    /// Returns the web view that currently owns playback.
    private let webViewProvider: () -> WKWebView?
    private let diagnostics: DiagnosticsStore
    /// Lock-screen / Control Center remote commands while the web `<video>` is audible.
    /// (A future native AVPlayer owner installs its own commands and this controller stands down.)
    private let webFallbackRemote: WebFallbackRemoteControl

    /// True while `NativePlayback` has the sound: it has its own lock-screen controls and session
    /// handling, and background.js stands down by itself.
    var nativeOwnsPlayback: () -> Bool = { false }
    /// When native last gave the sound back to the page.
    var nativeReleasedAt: () -> Date = { .distantPast }

    private var observers: [NSObjectProtocol] = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var resumeTask: Task<Void, Never>?
    private var taskExpiryTask: Task<Void, Never>?
    private var wasPlayingAtInterruption = false
    /// Native mirror of AVAudioSession interruption state; blocks background resume kicks
    /// while a call/Siri/other audio owns the session.
    private var interruptionActive = false
    /// Bumped on every resign/active event; async work from an older one stops.
    private var transition = 0
    private var interruptionTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var wentToBackground = false

    init(
        webViewProvider: @escaping () -> WKWebView?,
        diagnostics: DiagnosticsStore
    ) {
        self.webViewProvider = webViewProvider
        self.diagnostics = diagnostics
        self.webFallbackRemote = WebFallbackRemoteControl(
            webViewProvider: webViewProvider,
            diagnostics: diagnostics
        )

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillResignActive() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidBecomeActive() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidEnterBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillEnterForeground() }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.handleRouteChange(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Foreground / background

    /// Fires while the app is still on screen (lock button, Home, app switcher). The video has
    /// not been paused by the system yet, so this is the authoritative "was playing" snapshot.
    private func handleWillResignActive() {
        // Deliberately do NOT touch the audio session here. The category was fixed at launch
        // (non-mixable playback) and WebKit already has the shared session active while the
        // video is audible; changing category/activation during the lock transition interrupts
        // WebKit's audio pipeline (paused=false but ~1 s of silence).
        transition += 1
        let current = transition
        idleTask?.cancel()
        Task { [weak self] in
            guard let self, current == self.transition else { return }
            let playing = await self.evaluateBool(Self.leaveForegroundJS)
            guard current == self.transition else { return }
            let session = PlaybackAudioSession.statusText()
            Log.background.debug("willResignActive: session=\(session, privacy: .public) leaveForeground -> \(playing, privacy: .public)")
            self.diagnostics.appendLog(
                script: "background",
                level: "debug",
                message: "willResignActive session=\(session) playing=\(playing)"
            )
            // Lock-screen controls belong to any loaded track, playing or paused. Installing
            // them does not re-categorize or re-activate the session.
            var hasTrack = playing
            if !hasTrack { hasTrack = await self.evaluateBool(Self.hasTrackJS) }
            guard current == self.transition, hasTrack, !self.nativeOwnsPlayback() else { return }
            self.webFallbackRemote.install()
        }
    }

    /// The page was reloaded after its process died. Reopen the background cycle if the app is
    /// not on screen.
    func pageDidRestore() {
        guard UIApplication.shared.applicationState != .active else { return }
        handleWillResignActive()
    }

    /// The web player got the sound back from native. Off screen it needs the lock-screen controls.
    func nativeDidRelease() {
        guard UIApplication.shared.applicationState != .active, !nativeOwnsPlayback() else { return }
        webFallbackRemote.install()
    }

    /** Fires when the app is interactive again, or after a transient inactive state (Control Center). */
    private func handleDidBecomeActive() {
        transition += 1
        let current = transition
        endBackgroundTask()
        interruptionActive = false
        // Drop remote targets and clear Now Playing, but never deactivate or re-categorize the
        // session while WebKit may still be playing.
        webFallbackRemote.uninstall()
        Task { [weak self] in
            guard let self, current == self.transition else { return }
            _ = await self.evaluateBool(Self.enterForegroundJS)
            guard current == self.transition else { return }
            let detail = "didBecomeActive (enterForeground, session=\(PlaybackAudioSession.statusText()))"
            Log.background.debug("\(detail, privacy: .public)")
            self.diagnostics.appendLog(script: "background", level: "debug", message: detail)
            self.scheduleIdleDeactivate(current)
        }
    }

    /// After a real trip to the background, releases the session once nothing has played for a
    /// while, so other audio apps can resume. A pause between tracks is not "idle".
    private func scheduleIdleDeactivate(_ current: Int) {
        idleTask?.cancel()
        guard wentToBackground else { return }
        idleTask = Task { [weak self] in
            for _ in 0..<Self.idleDeactivateSeconds {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, current == self.transition else { return }
                let playing = await self.evaluateBool(Self.isPlayingJS)
                guard current == self.transition, !Task.isCancelled else { return }
                if playing || self.nativeOwnsPlayback() {
                    self.wentToBackground = false
                    return
                }
            }
            guard let self else { return }
            self.wentToBackground = false
            PlaybackAudioSession.deactivateIfIdle()
            self.diagnostics.appendLog(script: "background", level: "debug", message: "idle: released audio session")
        }
    }

    private func handleDidEnterBackground() {
        // No session call here either: willResignActive already left WebKit's active session
        // untouched, and re-calling setActive() during the background transition can fail or
        // race WebKit's takeover. The session stays active because media is playing.
        wentToBackground = true
        let hasTask = beginBackgroundTask()
        let session = PlaybackAudioSession.statusText()
        Log.background.info("didEnterBackground: session=\(session, privacy: .public) task=\(hasTask, privacy: .public)")
        diagnostics.appendLog(
            script: "background",
            level: "debug",
            message: "entered background (session=\(session), task=\(hasTask))"
        )

        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            var announcedResume = false
            for attempt in 1...Self.resumeAttempts {
                if attempt > 1 {
                    do {
                        try await Task.sleep(for: Self.resumeInterval)
                    } catch {
                        return
                    }
                }
                guard let self, !Task.isCancelled else { return }
                // While an AVAudioSession interruption is active, play() cannot produce sound;
                // skip rather than masking an interrupted pipeline as "playing".
                if self.interruptionActive { continue }
                let result = await self.evaluateBoolReportingErrors(Self.resumeJS, label: "resume#\(attempt)")
                if result.value {
                    Log.background.debug("background resume#\(attempt) -> true")
                    if !announcedResume {
                        announcedResume = true
                        self.diagnostics.appendLog(
                            script: "background",
                            level: "info",
                            message: "resumed playback after backgrounding"
                        )
                    }
                }
            }
            // Deliberately do NOT end the background task here: it is held until the app
            // returns (willEnterForeground) or the system expires it (~30 s), so WebKit has
            // time to hand audio over to background playback before the app can be suspended.
        }

        // Safety net: end the background task shortly before the system's own limit if the app
        // somehow never receives willEnterForeground. The system's expiration handler also
        // ends it.
        taskExpiryTask?.cancel()
        taskExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Self.backgroundTaskTimeLimitSeconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            Log.background.info("background task time limit reached")
            self.endBackgroundTask()
        }
    }

    private func handleWillEnterForeground() {
        Log.background.debug("willEnterForeground")
        endBackgroundTask()
        // The session was already activated when leaving the foreground; re-activating here
        // is unnecessary and would leave it active while the user is back in the foreground.
    }

    // MARK: Audio-session interruptions / route changes

    private func handleRouteChange(_ note: Notification) {
        let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
        let name = reason.map(String.init(describing:)) ?? String(raw)
        let detail = "audio route change reason=\(name) (\(raw)) session=\(PlaybackAudioSession.statusText())"
        Log.background.debug("\(detail, privacy: .public)")
        diagnostics.appendLog(script: "background", level: "debug", message: detail)

        guard reason == .oldDeviceUnavailable,
              let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription,
              previous.outputs.contains(where: { Self.personalOutputs.contains($0.portType) }) else { return }
        // The listener took the headphones out: never carry on through the speaker.
        resumeTask?.cancel()
        diagnostics.appendLog(script: "background", level: "info", message: "output lost: pausing")
        Task { [weak self] in _ = await self?.evaluateBool(Self.outputLostJS) }
    }

    private static let personalOutputs: Set<AVAudioSession.Port> = [
        .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio, .usbAudio
    ]

    private func handleMediaServicesReset() {
        let detail = "audio media services reset; session before=\(PlaybackAudioSession.statusText())"
        Log.background.info("\(detail, privacy: .public)")
        diagnostics.appendLog(script: "background", level: "info", message: detail)
        // The old activation is gone. Re-apply the category; activate only if music was on.
        PlaybackAudioSession.reapplyCategory()
        Task { [weak self] in
            guard let self, await self.evaluateBool(Self.shouldBePlayingJS) else { return }
            PlaybackAudioSession.activate()
        }
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        let session = AVAudioSession.sharedInstance()
        let category = session.category.rawValue
        let mode = session.mode.rawValue
        let otherAudio = session.isOtherAudioPlaying

        // NativePlayback handles its own; reacting here too could start the page under it.
        if nativeOwnsPlayback() {
            if type == .ended { interruptionActive = false }
            return
        }
        // WebKit taking the sound back from native interrupts the app's session, with no end.
        if type == .began, !otherAudio, Date().timeIntervalSince(nativeReleasedAt()) < 2 {
            diagnostics.appendLog(script: "background", level: "info",
                                  message: "audio interruption ignored: the page took the sound back from native")
            return
        }

        switch type {
        case .began:
            let reasonRaw = (info[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue
            let reasonText = reasonRaw.map(String.init) ?? "none"
            interruptionActive = true
            Log.background.info("audio interruption began; reason=\(reasonText, privacy: .public) category=\(category, privacy: .public) mode=\(mode, privacy: .public) otherAudio=\(otherAudio, privacy: .public)")
            diagnostics.appendLog(
                script: "background",
                level: "info",
                message: "audio interruption began (reason=\(reasonText) category=\(category) mode=\(mode) otherAudio=\(otherAudio))"
            )
            idleTask?.cancel()
            let previous = interruptionTask
            interruptionTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                // One call: stands the resume paths down and returns whether to resume later.
                let playing = await self.evaluateBool(Self.setInterruptionActiveJS)
                self.wasPlayingAtInterruption = playing
                self.diagnostics.appendLog(
                    script: "background",
                    level: "info",
                    message: "interruption began: wasPlaying=\(playing ? 1 : 0)"
                )
                Log.background.debug("was playing at interruption: \(playing, privacy: .public)")
            }

        case .ended:
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            let shouldResume = options.contains(.shouldResume)
            Log.background.info("audio interruption ended; shouldResume=\(shouldResume, privacy: .public) rawOptions=\(rawOptions, privacy: .public) category=\(category, privacy: .public) mode=\(mode, privacy: .public)")
            diagnostics.appendLog(
                script: "background",
                level: "info",
                message: "audio interruption ended; shouldResume=\(shouldResume) rawOptions=\(rawOptions) category=\(category) mode=\(mode)"
            )

            interruptionActive = false
            let previous = interruptionTask
            interruptionTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                let resume = self.wasPlayingAtInterruption
                self.wasPlayingAtInterruption = false
                _ = await self.evaluateBool(Self.clearInterruptionActiveJS)
                guard shouldResume else { return }
                // Category is already the stable playback category; this only re-activates if
                // the system deactivated it during the interruption (no category flip).
                PlaybackAudioSession.activate()
                guard resume else { return }
                let resumed = await self.evaluateBool(Self.resumeAfterInterruptionJS)
                Log.background.debug("interruption resume -> \(resumed, privacy: .public)")
                if resumed {
                    self.diagnostics.appendLog(
                        script: "background",
                        level: "info",
                        message: "resumed after audio interruption"
                    )
                }
            }

        @unknown default:
            break
        }
    }

    // MARK: Background task

    @discardableResult
    private func beginBackgroundTask() -> Bool {
        guard backgroundTask == .invalid else { return false }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Onlymusic.KeepPlaying") { [weak self] in
            // Called on the main thread. The task must be ended before this returns.
            MainActor.assumeIsolated {
                Log.background.info("background task expired")
                self?.diagnostics.appendLog(script: "background", level: "warn", message: "background task expired")
                self?.endBackgroundTask()
            }
        }
        return backgroundTask != .invalid
    }

    private func endBackgroundTask() {
        resumeTask?.cancel()
        resumeTask = nil
        taskExpiryTask?.cancel()
        taskExpiryTask = nil
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    // MARK: JS evaluation

    private func evaluateBool(_ script: String) async -> Bool {
        await evaluateBoolReportingErrors(script, label: nil).value
    }

    /// Evaluates a JS snippet returning a boolean. When `label` is set, errors are appended to
    /// diagnostics (throttled) so a failing background evaluation is visible in the app.
    private func evaluateBoolReportingErrors(_ script: String, label: String?) async -> (value: Bool, error: String?) {
        do {
            guard let webView = webViewProvider() else { return (false, "no web view") }
            let value = try await webView.evaluateJavaScript(script)
            if let number = value as? NSNumber { return (number.boolValue, nil) }
            return (value as? Bool ?? false, nil)
        } catch {
            let message = error.localizedDescription
            if let label {
                Log.background.error("\(label, privacy: .public) evaluate failed: \(message, privacy: .public)")
                let attempt = Int(label.dropFirst("resume#".count)) ?? 0
                if attempt <= 3 {
                    diagnostics.appendLog(
                        script: "background",
                        level: "warn",
                        message: "\(label) JS evaluate failed: \(message)"
                    )
                }
            }
            return (false, message)
        }
    }
}
