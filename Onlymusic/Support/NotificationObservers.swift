import Foundation

/// Notification handlers that run on the main actor and end with this object.
@MainActor
final class NotificationObservers {
    private var tokens: [NSObjectProtocol] = []

    func add(_ name: Notification.Name, object: Any? = nil,
             _ action: @escaping @MainActor @Sendable (Notification) -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { note in
            MainActor.assumeIsolated { action(note) }
        })
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }
}
