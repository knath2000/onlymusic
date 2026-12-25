import AVFoundation

/// Owns the app-wide audio session so the web view's media (and the native handoff player)
/// can keep playing while Onlymusic is in the background. Paired with `UIBackgroundModes: audio`
/// in Config/Info.plist. See docs/ARCHITECTURE.md §7.
///
/// The session has ONE stable category: `.playback` / `.moviePlayback` without
/// `.mixWithOthers`. It is configured while inactive at launch, and WebKit activates it when
/// media starts. As a music app Onlymusic is always eligible to own `MPNowPlayingInfoCenter` /
/// `MPRemoteCommandCenter`; there is no mixable↔exclusive upgrade step to perform at lock time.
///
/// Changing an active session's category or deactivating it while WebKit is rendering audio
/// interrupts the audio pipeline (the element keeps reporting `paused=false` while the user
/// hears silence). So this type never flips category between modes and only deactivates when
/// nothing is playing.
enum PlaybackAudioSession {
    /// Last category/activation error, mirrored into diagnostics by `BackgroundPlaybackKeeper`.
    private(set) static var lastErrorDescription: String?

    private static var hasActivated = false

    /// Whether the *system* session currently has the non-mixable playback category (the
    /// `exclusive` intent is gone; this is the single steady state).
    static var categoryIsExclusive: Bool {
        let session = AVAudioSession.sharedInstance()
        return session.category == .playback
            && session.mode == .moviePlayback
            && !session.categoryOptions.contains(.mixWithOthers)
    }

    /// Sets the single non-mixable playback category at launch and leaves the session inactive:
    /// WebKit activates it when playback starts. Safe to call repeatedly.
    static func configure() {
        applyCategory()
        hasActivated = false
    }

    /// Re-asserts the stable playback category if the system/WebKit reset it, and makes sure the
    /// session is active. Idempotent: when the category is already correct the category is not
    /// touched (so an already-active WebKit session is not interrupted). Never falls back to a
    /// different category.
    @discardableResult
    static func activate() -> Bool {
        var categoryOK = true
        if !categoryIsExclusive {
            categoryOK = applyCategory()
        }
        let activeOK = setActive(true, label: "setActive(playback)")
        if activeOK { hasActivated = true }
        return categoryOK && activeOK
    }

    /// Re-applies the category without activating the session.
    static func reapplyCategory() {
        if !categoryIsExclusive { applyCategory() }
    }

    /// Kept as an alias for the native handoff design docs; activates the same single session.
    @discardableResult
    static func activateExclusive() -> Bool {
        activate()
    }

    /// Deactivates the session when playback is idle (foreground return with nothing playing).
    /// Never changes the category and never called while WebKit is still rendering audio.
    static func deactivateIfIdle() {
        guard hasActivated || categoryIsExclusive else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // Already inactive / not owning the session is fine.
        }
        hasActivated = false
    }

    @discardableResult
    private static func applyCategory() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            lastErrorDescription = nil
            return true
        } catch {
            lastErrorDescription = "setCategory(playback): \(error.localizedDescription)"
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

    /// Short diagnostic snapshot for logs.
    static func statusText() -> String {
        let session = AVAudioSession.sharedInstance()
        let category = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let opts = session.categoryOptions.contains(.mixWithOthers) ? "mixWithOthers" : "exclusive"
        let live = categoryIsExclusive ? "exclusive" : (session.categoryOptions.contains(.mixWithOthers) ? "mixable" : "other")
        let error = lastErrorDescription.map { " error=\($0)" } ?? ""
        return "category=\(category)/\(mode) options=\(opts) live=\(live) activated=\(hasActivated ? 1 : 0)\(error)"
    }
}
