import AppKit
import Foundation
@preconcurrency import UserNotifications
import HermesBotCore

extension WaitingAlerts {
    /// Live macOS alerts: system notifications (when running as a `.app` bundle) and a single
    /// informational Dock bounce. Never prompts for notification permission until `notify` runs.
    static func live() -> WaitingAlerts {
        let bridge = SystemNotificationBridge()
        let alerts = WaitingAlerts(
            post: { bridge.post($0) },
            remove: { bridge.remove($0) },
            bounce: { NSApp.requestUserAttention(.informationalRequest) },
            cancelBounce: { NSApp.cancelUserAttentionRequest($0) }
        )
        bridge.onSelectBot = { [weak alerts] botID in
            alerts?.selectBot(botID)
        }
        bridge.installDelegateIfBundled()
        return alerts
    }
}

/// Bridges `UNUserNotificationCenter` safely. Guarded to `.app` bundles because
/// `UNUserNotificationCenter.current()` aborts unbundled executables (`swift run` / `swift test`).
@MainActor
private final class SystemNotificationBridge: NSObject, UNUserNotificationCenterDelegate {
    var onSelectBot: ((String) -> Void)?
    /// Identifiers still wanted; checked both before and after awaiting `add` so a question
    /// that settled while submission was in flight never leaves a stale banner behind.
    private var liveIDs: Set<String> = []
    /// Coalesces concurrent first-time permission prompts into one.
    private var authTask: Task<Bool, Never>?

    /// `UNUserNotificationCenter.current()` throws an uncatchable Obj-C exception outside a `.app`.
    private static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func installDelegateIfBundled() {
        guard Self.isBundledApp else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func post(_ notice: WaitingAlerts.Notice) {
        guard Self.isBundledApp else { return }
        liveIDs.insert(notice.id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.ensureAuthorized(), self.liveIDs.contains(notice.id) else { return }
            let content = UNMutableNotificationContent()
            content.title = notice.botTitle
            content.body = notice.body
            content.sound = .default
            content.userInfo = ["botID": notice.botID]
            let request = UNNotificationRequest(identifier: notice.id, content: content, trigger: nil)
            let center = UNUserNotificationCenter.current()
            try? await center.add(request)
            // Recheck after submission: if the question settled while `add` was suspended,
            // `remove` ran before registration completed, so clear it now.
            if !self.liveIDs.contains(notice.id) {
                center.removePendingNotificationRequests(withIdentifiers: [notice.id])
                center.removeDeliveredNotifications(withIdentifiers: [notice.id])
            }
        }
    }

    func remove(_ ids: [String]) {
        for id in ids { liveIDs.remove(id) }
        guard Self.isBundledApp, !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func ensureAuthorized() async -> Bool {
        if let existing = authTask { return await existing.value }
        let task = Task { @MainActor () -> Bool in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                return true
            case .notDetermined:
                return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            default:
                return false
            }
        }
        authTask = task
        let granted = await task.value
        if authTask == task { authTask = nil }
        return granted
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await MainActor.run {
            let visible = NSApp.isActive && NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
            return visible ? [] : [.banner, .sound]
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let botID = response.notification.request.content.userInfo["botID"] as? String
        await MainActor.run {
            if let botID { self.onSelectBot?(botID) }
            NSApp.activate()
            for window in NSApp.windows where window.canBecomeMain {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
