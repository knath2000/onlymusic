import AVFoundation
import UIKit
import WebKit

/// Keeps the web view's audio playing while Onlymusic is in the background.
///
/// WebKit pauses or suspends web content when the app leaves the foreground. This keeper:
///  - on `willResignActive` (app still on screen) tells `background.js` to snapshot whether
///    the video was playing — the system pause that follows must not erase that fact;
///  - on `didEnterBackground` activates the `.playback` audio session, takes a background
///    task and calls `window.__onlymusicBg.resume()` immediately and then every 150 ms for about
///    1 s (background.js also runs its own page-side self-heal interval in that window); the
///    background task itself is held until the app returns to the foreground (or ~30 s) so
///    WebKit can establish background audio before the app is suspended;
///  - on `didBecomeActive` tells `background.js` the background cycle is over;
///  - resumes playback after audio-session interruptions (calls, Siri, other audio apps)
///    when the system says `.shouldResume`.
@MainActor
final class BackgroundPlaybackKeeper {
    private static let leaveForegroundJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.leaveForeground && window.__onlymusicBg.leaveForeground());}catch(e){return false;}})()"
    private static let enterForegroundJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.enterForeground && window.__onlymusicBg.enterForeground());}catch(e){return false;}})()"
    private static let resumeJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.resume && window.__onlymusicBg.resume());}catch(e){return false;}})()"
    private static let isPlayingJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.isPlaying && window.__onlymusicBg.isPlaying());}catch(e){return false;}})()"
    private static let resumeAfterInterruptionJS = "(function(){try{return !!(window.__onlymusicBg && window.__onlymusicBg.resumeAfterInterruption && window.__onlymusicBg.resumeAfterInterruption());}catch(e){return false;}})()"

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

    private var observers: [NSObjectProtocol] = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var resumeTask: Task<Void, Never>?
    private var taskExpiryTask: Task<Void, Never>?
    private var wasPlayingAtInterruption = false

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
            Task { @MainActor in self?.handleWillResignActive() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidBecomeActive() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidEnterBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWillEnterForeground() }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleMediaServicesReset() }
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Foreground / background

    private func audioSessionStatus(_ activated: Bool) -> String {
        if activated { return "audioSession=ok" }
        let detail = PlaybackAudioSession.lastErrorDescription ?? "unknown"
        return "audioSession=failed(\(detail))"
    }

    /// Fires while the app is still on screen (lock button, Home, app switcher). The video has
    /// not been paused by the system yet, so this is the authoritative "was playing" snapshot.
    private func handleWillResignActive() {
        let activated = PlaybackAudioSession.activate()
        let session = audioSessionStatus(activated)
        Task { [weak self] in
            guard let self else { return }
            let playing = await self.evaluateBool(Self.leaveForegroundJS)
            Log.background.debug("willResignActive: \(session, privacy: .public) leaveForeground -> \(playing, privacy: .public)")
            self.diagnostics.appendLog(
                script: "background",
                level: "debug",
                message: "willResignActive \(session) playing=\(playing)"
            )
            // Web lock-screen controls: installs the exclusive session + Now Playing and
            // forwards play/pause/seek/next/previous to the page (WebFallbackRemoteControl).
            if playing {
                self.webFallbackRemote.install()
            }
        }
    }

    /** Fires when the app is interactive again, or after a transient inactive state (Control Center). */
    private func handleDidBecomeActive() {
        endBackgroundTask()
        // Deliberately do NOT activate the audio session in the foreground: an active,
        // non-mixed main-process session interrupted WebKit's audio when the watch video
        // unmuted (audio interruption .began -> WebKit paused the video). Activation happens
        // on willResignActive / didEnterBackground and after interruptions end.
        webFallbackRemote.uninstall()
        // Drop the exclusive session and return to the inactive mixable baseline so WebKit's
        // foreground audio is not interrupted and the lock screen Now Playing is handed back
        // to the web player.
        let wasExclusive = PlaybackAudioSession.isExclusive
        PlaybackAudioSession.restoreForeground()
        diagnostics.appendLog(
            script: "background",
            level: "debug",
            message: "didBecomeActive (audio session restored to inactive mixable, wasExclusive=\(wasExclusive ? 1 : 0))"
        )
        Task { [weak self] in
            guard let self else { return }
            _ = await self.evaluateBool(Self.enterForegroundJS)
            Log.background.debug("didBecomeActive: enterForeground")
        }
    }

    private func handleDidEnterBackground() {
        let activated = PlaybackAudioSession.activate()
        let session = audioSessionStatus(activated)
        let hasTask = beginBackgroundTask()
        Log.background.info("didEnterBackground: \(session, privacy: .public) task=\(hasTask, privacy: .public)")
        diagnostics.appendLog(
            script: "background",
            level: "debug",
            message: "entered background (\(session), task=\(hasTask))"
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
                if attempt == 1 {
                    // Make sure the audio session is active right before WebKit is asked to play.
                    PlaybackAudioSession.activate()
                }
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
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw).map(String.init(describing:)) ?? String(raw)
        let detail = "audio route change reason=\(reason) (\(raw)) session=\(PlaybackAudioSession.statusText())"
        Log.background.debug("\(detail, privacy: .public)")
        diagnostics.appendLog(script: "background", level: "debug", message: detail)
    }

    private func handleMediaServicesReset() {
        let detail = "audio media services reset; session before=\(PlaybackAudioSession.statusText())"
        Log.background.info("\(detail, privacy: .public)")
        diagnostics.appendLog(script: "background", level: "info", message: detail)
        // Re-assert the session we intended (exclusive while the web fallback owns the lock
        // screen, otherwise the background baseline). WebFallbackRemoteControl also re-asserts
        // its exclusive session every 500 ms tick.
        if PlaybackAudioSession.isExclusive {
            PlaybackAudioSession.activateExclusive()
        } else {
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

        switch type {
        case .began:
            let reasonRaw = (info[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue
            let reasonText = reasonRaw.map(String.init) ?? "none"
            Log.background.info("audio interruption began; reason=\(reasonText, privacy: .public) category=\(category, privacy: .public) mode=\(mode, privacy: .public) otherAudio=\(otherAudio, privacy: .public)")
            diagnostics.appendLog(
                script: "background",
                level: "info",
                message: "audio interruption began (reason=\(reasonText) category=\(category) mode=\(mode) otherAudio=\(otherAudio))"
            )
            Task { [weak self] in
                guard let self else { return }
                let playing = await self.evaluateBool(Self.isPlayingJS)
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

            let resume = wasPlayingAtInterruption
            wasPlayingAtInterruption = false
            guard shouldResume else { return }

            PlaybackAudioSession.activate()
            guard resume else { return }

            Task { [weak self] in
                guard let self else { return }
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
            // Expiration handler: called shortly before the system suspends the app.
            Task { @MainActor in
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
