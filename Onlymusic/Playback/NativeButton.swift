import Foundation

/// Decides whether a play/pause command during native playback was really a press. When native
/// takes the sound from the page, or another app takes it from both, a command nobody pressed can
/// reach the paused page.
enum NativeButton {
    enum Source: String {
        /// `MPRemoteCommandCenter`: always a press.
        case app
        /// WebKit's media-button handlers.
        case page
        /// The play button shown in the page.
        case tap
    }

    /// How long after native takes the sound a command through the page isn't trusted.
    static let settling = 2.0

    static func accepts(_ action: String, from source: Source, sinceTakeover: Double, interrupted: Bool) -> Bool {
        guard source == .page, action == "play" || action == "pause" else { return true }
        return !interrupted && sinceTakeover >= settling
    }
}
