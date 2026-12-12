import HermesKit
import UserNotifications

/// Opens a notification before it is shown: what came says only "New message", with the
/// words sealed beside it. One that cannot be opened is shown as it came.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest, withContentHandler show: @escaping (UNNotificationContent) -> Void) {
        let group = Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String
        guard let words = PushWords(in: request.content.userInfo, from: PushKeychain(group: group)),
              let content = request.content.mutableCopy() as? UNMutableNotificationContent
        else { return show(request.content) }
        content.title = words.title
        content.body = words.body
        show(content)
    }
}
