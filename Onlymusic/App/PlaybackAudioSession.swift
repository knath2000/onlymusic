import AVFoundation

/// Owns the app-wide audio session so the web view's media (and the native handoff player)
/// can keep playing while Onlymusic is in the background. Paired with `UIBackgroundModes: audio`
/// in Config/Info.plist. See docs/ARCHITECTURE.md §7.
///
/// Two modes:
///  - **Mixable** (default): `.playback` + `.mixWithOthers`, used for foreground / the old web
///    background fallback. Activating it at `willResignActive` does not interrupt WebKit's
///    already-playing audio. A mixable app is NOT eligible to be the system's Now Playing app.
///  - **Exclusive** (native AVPlayer handoff only): `.playback` WITHOUT `.mixWithOthers`,
///    activated from `NativeAudioHandoff` right before the native player is unmuted (after the
///    page has muted + paused the web `<video>` and the handoff seek has finished). This makes
///    Onlymusic eligible to own `MPNowPlayingInfoCenter` / `MPRemoteCommandCenter`.
enum PlaybackAudioSession {
    /// Last category/activation error, mirrored into diagnostics by `BackgroundPlaybackKeeper`.
    private(set) static var lastErrorDescription: String?

    private static var exclusive = false
    private static var hasActivated = false

    static var isExclusive: Bool { exclusive }

    /// Whether the *system* session currently has the non-mixable playback category (build 37:
    /// the `exclusive` flag is only our intent; WebKit can reset the real category).
    static var categoryIsExclusive: Bool {
        let session = AVAudioSession.sharedInstance()
        return session.category == .playback
            && session.mode == .moviePlayback
            && !session.categoryOptions.contains(.mixWithOthers)
    }

    /// Sets the mixable category at launch but leaves the session inactive in the foreground:
    /// an already-active, non-mixed main-process session interrupted WebKit's audible playback
    /// when the watch video unmuted (foreground pause + AVAudioSession interruption .began).
    /// Safe to call repeatedly.
    static func configure() {
        applyCategory(mixable: true)
        exclusive = false
        hasActivated = false
    }

    /// Baseline activation for background playback (willResignActive / didEnterBackground).
    /// Never downgrades an exclusive handoff session: once exclusive, this re-asserts the
    /// exclusive category/activation instead (WebKit may have reset the shared session).
    @discardableResult
    static func activate() -> Bool {
        if exclusive {
            return activateExclusive()
        }
        applyCategory(mixable: true)
        let ok = setActive(true, label: "setActive(mixable)")
        if ok { hasActivated = true }
        return ok
    }

    /// Upgrade to (or re-assert) the non-mixable session that makes Onlymusic eligible to own Now
    /// Playing / lock screen controls. Build 37 no longer deactivates an already-active session
    /// to switch category: deactivating mid-handoff could stop the AVPlayer that just started.
    /// Also safe to call every refresh tick: it re-applies the category if WebKit reset it and
    /// calls `setActive(true)` again in case WebKit deactivated the shared session.
    @discardableResult
    static func activateExclusive() -> Bool {
        let session = AVAudioSession.sharedInstance()
        if !categoryIsExclusive {
            // Changing the category on an active session is allowed; if the system refuses it,
            // fall back to the old deactivate -> setCategory -> activate sequence.
            if !applyCategory(mixable: false) {
                if exclusive || hasActivated {
                    deactivateSession(session)
                }
                _ = applyCategory(mixable: false)
            }
        }
        let ok = setActive(true, label: "setActive(exclusive)")
        if ok {
            exclusive = true
            hasActivated = true
        } else {
            // Keep the baseline category as a safe fallback.
            applyCategory(mixable: true)
            exclusive = false
        }
        return ok
    }

    /// Hand background audio back to the web fallback path while staying in the background:
    /// deactivate, restore the mixable category and activate it (non-interrupting for WebKit).
    static func returnToMixableActive() {
        let session = AVAudioSession.sharedInstance()
        if exclusive || hasActivated {
            deactivateSession(session)
        }
        applyCategory(mixable: true)
        exclusive = false
        let ok = setActive(true, label: "setActive(mixable)")
        hasActivated = ok
    }

    /// Called on returning to the foreground: deactivate and restore the mixable category
    /// (left inactive in the foreground) so WebKit audio is not interrupted.
    static func restoreForeground() {
        let session = AVAudioSession.sharedInstance()
        if exclusive || hasActivated {
            deactivateSession(session)
        }
        applyCategory(mixable: true)
        exclusive = false
        hasActivated = false
    }

    @discardableResult
    private static func applyCategory(mixable: Bool) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            let options: AVAudioSession.CategoryOptions = mixable ? [.mixWithOthers] : []
            try session.setCategory(.playback, mode: .moviePlayback, options: options)
            lastErrorDescription = nil
            return true
        } catch {
            lastErrorDescription = "setCategory(mixable=\(mixable ? 1 : 0)): \(error.localizedDescription)"
            NSLog("[Onlymusic] audio session category failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func setActive(_ active: Bool, label: String) -> Bool {
        do {
            try AVAudioSession.sharedInstance().setActive(active)
            lastErrorDescription = nil
            return true
        } catch {
            lastErrorDescription = "\(label): \(error.localizedDescription)"
            NSLog("[Onlymusic] audio session activation failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func deactivateSession(_ session: AVAudioSession) {
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // Already inactive / not owning the session is fine.
        }
    }

    /// Short diagnostic snapshot for logs.
    static func statusText() -> String {
        let session = AVAudioSession.sharedInstance()
        let category = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let opts = session.categoryOptions.contains(.mixWithOthers) ? "mixWithOthers" : "exclusive"
        let live = categoryIsExclusive ? "exclusive" : (session.categoryOptions.contains(.mixWithOthers) ? "mixable" : "other")
        return "category=\(category)/\(mode) options=\(opts) live=\(live) activated=\(hasActivated ? 1 : 0)"
    }
}
