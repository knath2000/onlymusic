import UIKit

/// Keeps the app awake while it is needed. One background task at a time; it always ends, at the
/// latest when iOS says so.
@MainActor
final class BackgroundTaskHold {
    enum Ending {
        /// iOS took it back.
        case expired
        /// The limit given to `begin` was reached.
        case limitReached
    }

    private let name: String
    /// Not called by `end()`.
    private let onForcedEnd: (Ending) -> Void
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var limitTask: Task<Void, Never>?

    init(_ name: String, onForcedEnd: @escaping (Ending) -> Void = { _ in }) {
        self.name = name
        self.onForcedEnd = onForcedEnd
    }

    /// If it is already held, only a new `limit` (seconds from now) takes effect.
    /// False if iOS gave no background time.
    @discardableResult
    func begin(limit: Double? = nil) -> Bool {
        if identifier == .invalid {
            identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                // Called on the main thread. The task must be ended before this returns.
                MainActor.assumeIsolated { self?.forceEnd(.expired) }
            }
        }
        guard identifier != .invalid else { return false }
        if let limit {
            limitTask?.cancel()
            limitTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(limit)) } catch { return }
                self?.forceEnd(.limitReached)
            }
        }
        return true
    }

    func end() {
        limitTask?.cancel()
        limitTask = nil
        guard identifier != .invalid else { return }
        let ending = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(ending)
    }

    private func forceEnd(_ ending: Ending) {
        guard identifier != .invalid else { return }
        end()
        onForcedEnd(ending)
    }
}
