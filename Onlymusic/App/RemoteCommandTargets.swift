import MediaPlayer
import UIKit

/// The lock-screen / Control Center buttons, for whichever player owns the sound: the web player
/// (`WebFallbackRemoteControl`) or the native one (`NativePlayback`). Only one is installed at a
/// time.
@MainActor
final class RemoteCommandTargets {
    struct Handlers {
        let play: @MainActor () -> Void
        let pause: @MainActor () -> Void
        let toggle: @MainActor () -> Void
        let seek: @MainActor (Double) -> Void
        let next: @MainActor () -> Void
        let previous: @MainActor () -> Void
    }

    private let handlers: Handlers
    private var tokens: [(MPRemoteCommand, Any)] = []

    init(_ handlers: Handlers) {
        self.handlers = handlers
    }

    func install() {
        guard tokens.isEmpty else { return }
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()
        let handlers = handlers
        // iOS may call the targets on any thread, so they only pass the press on to the main actor.
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor () -> Void) {
            command.isEnabled = true
            tokens.append((command, command.addTarget { @Sendable _ in
                Task { @MainActor in action() }
                return .success
            }))
        }
        add(center.playCommand, handlers.play)
        add(center.pauseCommand, handlers.pause)
        add(center.togglePlayPauseCommand, handlers.toggle)
        add(center.nextTrackCommand, handlers.next)
        add(center.previousTrackCommand, handlers.previous)
        let seekCommand = center.changePlaybackPositionCommand
        seekCommand.isEnabled = true
        tokens.append((seekCommand, seekCommand.addTarget { @Sendable event in
            guard let seek = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = seek.positionTime
            Task { @MainActor in handlers.seek(position) }
            return .success
        }))
    }

    /// WKWebView can wipe remote-command targets when its media state changes. New targets are
    /// added before the old ones are removed so there is never a gap.
    func refresh() {
        let old = tokens
        tokens = []
        install()
        for (command, token) in old { command.removeTarget(token) }
    }

    func remove() {
        for (command, token) in tokens { command.removeTarget(token) }
        tokens.removeAll()
    }
}
