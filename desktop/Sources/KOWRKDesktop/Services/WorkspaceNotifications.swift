import UserNotifications

@MainActor
final class WorkspaceNotifications: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((String) -> Void)?
    private var requested = false

    func requestPermission() {
        guard !requested else { return }
        requested = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func show(id: String, title: String, body: String, audible: Bool = true) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if audible { content.sound = .default }
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    func remove(id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let id = Self.conversation(in: identifier) {
            Task { @MainActor [weak self] in self?.onOpen?(id) }
        }
        completionHandler()
    }

    // "message-<conversation>-<seq>"; conversation ids contain no dashes.
    nonisolated private static func conversation(in identifier: String) -> String? {
        let prefix = "message-"
        guard identifier.hasPrefix(prefix) else { return nil }
        let rest = identifier.dropFirst(prefix.count)
        guard let cut = rest.lastIndex(of: "-") else { return nil }
        return String(rest[..<cut])
    }
}
