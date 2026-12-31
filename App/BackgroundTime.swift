import UIKit

/// The extra time iOS gives an app to finish work in the background.
///
/// Has a lock because iOS takes the time back on the main thread, and expects an answer within about
/// a second.
final class BackgroundTime: @unchecked Sendable {
    private let lock = NSLock()
    private var task = UIBackgroundTaskIdentifier.invalid

    /// Does nothing if the app already has it. `onExpiry` runs on the main thread, just before the
    /// time is given back.
    func begin(onExpiry: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "resume recording") { [weak self] in
            onExpiry()
            self?.end()
        }
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
