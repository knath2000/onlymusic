import AVFoundation
import UIKit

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
    /// Seconds of silence after returning to the app before the audio session is released.
    private static let idleDeactivateSeconds = 10

    /// Background resume cadence: one attempt immediately on `didEnterBackground`, then one
    /// every 150 ms. Covers the 3 s transition window in background.js (system pauses can land
    /// ~1.5 s after willResignActive as WebKit enters the background).
    private static let resumeInterval: Duration = .milliseconds(150)
    private static let resumeAttempts = 20

    /// How long the background task is held after backgrounding (independent of the 3 s resume
    /// window). Ending the task ~1 s after backgrounding let iOS suspend the app before
    /// WebKit's background audio was established: the video stayed `paused=false` in JS (so
    /// resume attempts reported success) while audio went silent. Holding the task for the
    /// whole ~30 s the system grants gives background audio time to take over; after that the
    /// `audio` background mode keeps the app running while media plays. The task is ended as
    /// soon as the app returns to the foreground, or by the expiration handler.
    private static let backgroundTaskTimeLimitSeconds = 28.0

    private let page: PagePlayer
    private let diagnostics: DiagnosticsStore
    /// Lock-screen / Control Center remote commands while the web `<video>` is audible.
    private let webFallbackRemote: WebFallbackRemoteControl

    /// While it has the sound it has its own lock-screen controls and session handling, and
    /// background.js stands down by itself.
    private let native: NativePlayback

    private let observers = NotificationObservers()
    private lazy var awake = BackgroundTaskHold("Onlymusic.KeepPlaying") { [weak self] ending in
        self?.resumeTask?.cancel()
        switch ending {
        case .expired: self?.log("background task expired", level: .warn)
        case .limitReached: self?.log("background task time limit reached")
        }
    }
    private var resumeTask: Task<Void, Never>?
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
        page: PagePlayer,
        native: NativePlayback,
        diagnostics: DiagnosticsStore
    ) {
        self.page = page
        self.native = native
        self.diagnostics = diagnostics
        self.webFallbackRemote = WebFallbackRemoteControl(
            page: page,
            diagnostics: diagnostics
        )

        observers.add(UIApplication.willResignActiveNotification) { [weak self] _ in self?.handleWillResignActive() }
        observers.add(UIApplication.didBecomeActiveNotification) { [weak self] _ in self?.handleDidBecomeActive() }
        observers.add(UIApplication.didEnterBackgroundNotification) { [weak self] _ in self?.handleDidEnterBackground() }
        // The session was already active when leaving, so there is nothing else to do here.
        observers.add(UIApplication.willEnterForegroundNotification) { [weak self] _ in self?.stopHolding() }
        let session = AVAudioSession.sharedInstance()
        observers.add(AVAudioSession.interruptionNotification, object: session) { [weak self] in self?.handleInterruption($0) }
        observers.add(AVAudioSession.routeChangeNotification, object: session) { [weak self] in self?.handleRouteChange($0) }
        observers.add(AVAudioSession.mediaServicesWereResetNotification, object: session) { [weak self] _ in
            self?.handleMediaServicesReset()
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
            let playing = await self.page.ask(.leaveForeground)
            guard current == self.transition else { return }
            let session = PlaybackAudioSession.statusText()
            self.log("willResignActive session=\(session) playing=\(playing)", level: .debug)
            // Lock-screen controls belong to any loaded track, playing or paused. Installing
            // them does not re-categorize or re-activate the session.
            var hasTrack = playing
            if !hasTrack { hasTrack = await self.page.ask(.hasTrack) }
            guard current == self.transition, hasTrack, !self.native.ownsPlayback else { return }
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
        guard UIApplication.shared.applicationState != .active, !native.ownsPlayback else { return }
        webFallbackRemote.install()
    }

    /// Native goes on after the web player stayed silent: its lock-screen controls replace these.
    func nativeWillTake() {
        webFallbackRemote.uninstall()
    }

    /** Fires when the app is interactive again, or after a transient inactive state (Control Center). */
    private func handleDidBecomeActive() {
        transition += 1
        let current = transition
        stopHolding()
        interruptionActive = false
        // Drop remote targets and clear Now Playing, but never deactivate or re-categorize the
        // session while WebKit may still be playing.
        webFallbackRemote.uninstall()
        Task { [weak self] in
            guard let self, current == self.transition else { return }
            await self.page.ask(.enterForeground)
            guard current == self.transition else { return }
            self.log("didBecomeActive (enterForeground, session=\(PlaybackAudioSession.statusText()))", level: .debug)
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
                let playing = await self.page.ask(.isPlaying)
                guard current == self.transition, !Task.isCancelled else { return }
                if playing || self.native.ownsPlayback {
                    self.wentToBackground = false
                    return
                }
            }
            guard let self else { return }
            self.wentToBackground = false
            PlaybackAudioSession.deactivateIfIdle()
            self.log("idle: released audio session", level: .debug)
        }
    }

    private func handleDidEnterBackground() {
        // No session call here either: willResignActive already left WebKit's active session
        // untouched, and re-calling setActive() during the background transition can fail or
        // race WebKit's takeover. The session stays active because media is playing.
        wentToBackground = true
        // The limit is a safety net just short of the system's own, in case willEnterForeground
        // never arrives.
        let hasTask = awake.begin(limit: Self.backgroundTaskTimeLimitSeconds)
        let session = PlaybackAudioSession.statusText()
        log("entered background (session=\(session), task=\(hasTask))", level: .debug)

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
                do {
                    if try await self.page.run(.resume), !announcedResume {
                        announcedResume = true
                        self.log("resumed playback after backgrounding (resume#\(attempt))")
                    }
                } catch {
                    if attempt <= 3 {
                        self.log("resume#\(attempt) JS evaluate failed: \(error.localizedDescription)", level: .warn)
                    }
                }
            }
            // Deliberately do NOT end the background task here: it is held until the app
            // returns (willEnterForeground) or the system expires it (~30 s), so WebKit has
            // time to hand audio over to background playback before the app can be suspended.
        }
    }

    private func stopHolding() {
        resumeTask?.cancel()
        resumeTask = nil
        awake.end()
    }

    // MARK: Audio-session interruptions / route changes

    private func handleRouteChange(_ note: Notification) {
        let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
        let name = reason.map(String.init(describing:)) ?? String(raw)
        log("audio route change reason=\(name) (\(raw)) session=\(PlaybackAudioSession.statusText())", level: .debug)

        guard reason == .oldDeviceUnavailable,
              let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription,
              previous.outputs.contains(where: { Self.personalOutputs.contains($0.portType) }) else { return }
        // The listener took the headphones out: never carry on through the speaker.
        resumeTask?.cancel()
        log("output lost: pausing")
        Task { [weak self] in await self?.page.ask(.outputLost) }
    }

    private static let personalOutputs: Set<AVAudioSession.Port> = [
        .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio, .usbAudio
    ]

    private func handleMediaServicesReset() {
        log("audio media services reset; session before=\(PlaybackAudioSession.statusText())")
        // The old activation is gone. Re-apply the category; activate only if music was on.
        PlaybackAudioSession.reapplyCategory()
        Task { [weak self] in
            guard let self else { return }
            var wanted = await self.page.ask(.isPlaying)
            if !wanted { wanted = await self.page.ask(.shouldBePlaying) }
            guard wanted else { return }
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
        if native.ownsPlayback {
            if type == .ended { interruptionActive = false }
            return
        }
        // WebKit taking the sound back from native interrupts the app's session, with no end.
        if type == .began, !otherAudio, Date().timeIntervalSince(native.releasedAt) < 2 {
            log("audio interruption ignored: the page took the sound back from native")
            return
        }

        switch type {
        case .began:
            let reasonRaw = (info[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue
            let reasonText = reasonRaw.map(String.init) ?? "none"
            interruptionActive = true
            log("audio interruption began (reason=\(reasonText) category=\(category) mode=\(mode) otherAudio=\(otherAudio))")
            idleTask?.cancel()
            let previous = interruptionTask
            interruptionTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                // One call: stands the resume paths down and returns whether to resume later.
                let playing = await self.page.ask(.setInterruptionActive(true))
                self.wasPlayingAtInterruption = playing
                self.log("interruption began: wasPlaying=\(playing ? 1 : 0)")
            }

        case .ended:
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            let shouldResume = options.contains(.shouldResume)
            log("audio interruption ended; shouldResume=\(shouldResume) rawOptions=\(rawOptions) category=\(category) mode=\(mode)")
            interruptionActive = false
            let previous = interruptionTask
            interruptionTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                let resume = self.wasPlayingAtInterruption
                self.wasPlayingAtInterruption = false
                await self.page.ask(.setInterruptionActive(false))
                guard shouldResume else { return }
                // Category is already the stable playback category; this only re-activates if
                // the system deactivated it during the interruption (no category flip).
                PlaybackAudioSession.activate()
                guard resume else { return }
                let resumed = await self.page.ask(.resumeAfterInterruption)
                self.log(resumed ? "resumed after audio interruption" : "not resumed after audio interruption")
            }

        @unknown default:
            break
        }
    }

    private func log(_ message: String, level: LogLevel = .info) {
        diagnostics.log(message, script: "background", level: level)
    }
}
