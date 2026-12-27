import Foundation

/// Notification handlers that run on the main actor and end with this object.
@MainActor
final class NotificationObservers {
    /// Unsafe only for `deinit`, which nothing else can run alongside.
    private nonisolated(unsafe) var tokens: [NSObjectProtocol] = []

    func add(_ name: Notification.Name, object: Any? = nil,
             _ action: @escaping @MainActor @Sendable (Notification) -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { @Sendable note in
            // Delivered on the main thread and not kept by the sender.
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated { action(note) }
        })
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }
}
