import Foundation

/// Tells the person outside the app when a bot is waiting on them while the window is not in
/// front: a system notification (asked for the first time one is needed, never at launch) and
/// one quiet bounce of the Dock icon. Clicking a notification brings the app forward to that bot.
@MainActor
public final class WaitingAlerts {
    public struct Notice: Equatable, Sendable {
        /// Stable identifier for this waiting question, used to clear the notification when it ends.
        public let id: String
        public let botID: String
        public let botTitle: String
        public let body: String
    }

    /// Called when the person clicks a notification, naming the bot it was for.
    public var onSelectBot: ((String) -> Void)?
    /// Called when a notification is clicked and the main window needs to be reopened.
    var onReopenWindow: (() -> Void)?

    private let postNotice: (Notice) -> Void
    private let removeNotices: ([String]) -> Void
    private let requestAttention: () -> Int
    private let cancelAttention: (Int) -> Void

    /// Active Dock attention request, cancelled when the app comes forward or every alerted notice clears.
    private var attentionRequest: Int?
    /// Identifiers of notifications posted and not yet removed, by bot.
    private var posted: [String: Set<String>] = [:]

    public init(
        post: @escaping (Notice) -> Void,
        remove: @escaping ([String]) -> Void,
        bounce: @escaping () -> Int,
        cancelBounce: @escaping (Int) -> Void
    ) {
        self.postNotice = post
        self.removeNotices = remove
        self.requestAttention = bounce
        self.cancelAttention = cancelBounce
    }

    /// No-op alerts, used in tests unless a test supplies its own spy.
    public static func silent() -> WaitingAlerts {
        WaitingAlerts(post: { _ in }, remove: { _ in }, bounce: { 0 }, cancelBounce: { _ in })
    }

    /// Alerts the person outside the app that a bot is waiting on them.
    func notify(_ notice: Notice) {
        posted[notice.botID, default: []].insert(notice.id)
        postNotice(notice)
        if let existing = attentionRequest {
            cancelAttention(existing)
        }
        attentionRequest = requestAttention()
    }

    /// Removes notifications for questions that are no longer waiting. Cancels the Dock
    /// bounce once no alerted question remains open.
    func reconcile(openIDs: Set<String>) {
        var toRemove: [String] = []
        for (botID, ids) in posted {
            let stale = ids.subtracting(openIDs)
            guard !stale.isEmpty else { continue }
            toRemove.append(contentsOf: stale)
            let remaining = ids.subtracting(stale)
            posted[botID] = remaining.isEmpty ? nil : remaining
        }
        if !toRemove.isEmpty { removeNotices(toRemove) }
        if posted.isEmpty { cancelBounce() }
    }

    /// Removes every notification posted for a bot (the person looked at it, or it was deleted).
    func clearBot(_ botID: String) {
        guard let ids = posted.removeValue(forKey: botID), !ids.isEmpty else { return }
        removeNotices(Array(ids))
        if posted.isEmpty { cancelBounce() }
    }

    /// The window came to the front: stop bouncing and clear notices for the bot on screen.
    func appCameForward(selectedBotID: String?) {
        cancelBounce()
        if let selectedBotID { clearBot(selectedBotID) }
    }

    /// Clears every posted notification and cancels any Dock bounce (leaving the gateway).
    func clearAll() {
        let all = posted.values.flatMap { $0 }
        posted = [:]
        if !all.isEmpty { removeNotices(all) }
        cancelBounce()
    }

    /// Handles clicking a notification (called by the system delegate and by tests).
    public func selectBot(_ botID: String) {
        clearBot(botID)
        cancelBounce()
        onReopenWindow?()
        onSelectBot?(botID)
    }

    private func cancelBounce() {
        guard let existing = attentionRequest else { return }
        attentionRequest = nil
        cancelAttention(existing)
    }
}
