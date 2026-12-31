import UserNotifications

/// The notifications that tell the user recording needs them.
struct UserAlerts {
    /// Called on any thread, with a description for the log.
    let onFailure: @Sendable (String) -> Void

    private static let pausedID = "paused"
    private static let urgentID = "failed"
    private static let pausedTitle = "Recording is paused"
    private static let pausedAdvice = "Open the app to continue. If you're on a call, wait until it ends."

    /// Returns nil if alerts are allowed, or a description for the log.
    static func requestPermission() async -> String? {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            return allowed ? nil : "notifications aren't allowed"
        } catch {
            return error.logDescription
        }
    }

    /// Repeats every five minutes until cancelled. It replaces itself, so alerts don't pile up.
    func scheduleRepeatingPaused() {
        notify(Self.pausedID, Self.pausedTitle, Self.pausedAdvice, after: 300, repeats: true)
    }

    func showPaused() {
        notify(Self.urgentID, Self.pausedTitle, Self.pausedAdvice, after: 1, repeats: false)
    }

    func showStoppedBecauseSavingFailed() {
        notify(Self.urgentID, "Recording stopped", "It couldn't be saved. Your iPhone's storage may be full.",
               after: 1, repeats: false)
    }

    func cancelAll() {
        let center = UNUserNotificationCenter.current(), ids = [Self.pausedID, Self.urgentID]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func notify(_ id: String, _ title: String, _ body: String, after seconds: Double, repeats: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: id, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: repeats))) { [onFailure] error in
            if let error { onFailure(error.logDescription) }
        }
    }
}
