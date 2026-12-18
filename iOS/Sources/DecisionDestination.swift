import HermesBotCore
import HermesKit
import SwiftUI

/// A notification identifies a request, never an answer. Match the conversation
/// before the request because two gateways or sessions can reuse a request id.
extension PhoneNotifications.PendingDecision {
    func matches(_ chat: ChatTarget) -> Bool {
        switch chat.kind {
        case .bot(let bot): target == .bot(bot.id)
        case .regular(let regular): target.isChat(regular.id, root: regular.lineageRootID)
        case .draft: false
        }
    }

    func groupRow(in group: String, approvals: [GroupApproval]) -> String? {
        guard target == .group(group), let request else { return nil }
        let matches = approvals.filter { $0.requestID == request }
        guard matches.count == 1 else { return nil }
        return matches[0].id
    }

    @MainActor func chatRow(in chat: ChatModel, target chatTarget: ChatTarget) -> String? {
        guard matches(chatTarget) else { return nil }
        switch destination {
        case .decision(let request): return chat.decisionRow(request)
        case .card(let reference): return chat.cardRow(reference)
        case .latestSettledCard: return nil
        }
    }
}

private struct RevealKey: Equatable {
    let pending: PhoneNotifications.PendingDecision?
    let row: String?
}

private struct RevealPendingCard: ViewModifier {
    let target: ChatTarget
    let chat: ChatModel
    let roster: RosterModel

    private struct Key: Equatable {
        let pending: PhoneNotifications.PendingDecision?
        let target: ChatTarget.ID
        let loaded: Bool
        let isWorking: Bool
        let connection: Int
        /// Non-paging refresh counter so `.card` retries after a concurrent chat-open read
        /// without self-cancelling during older-page loads.
        let refreshes: Int
        /// Observed only while resolving `.latestSettledCard` so paging `.card` never self-cancels.
        let shows: Int
    }

    func body(content: Content) -> some View {
        let notifications = PhoneNotifications.shared
        let pending = notifications.pendingDecision.flatMap {
            $0.needsCardResolution && $0.matches(target) ? $0 : nil
        }
        let loaded = chat.phase == .loaded
        let watchedShows = pending?.isLatestSettledCard == true ? chat.shows : 0
        content.task(
            id: Key(
                pending: pending,
                target: target.id,
                loaded: loaded,
                isWorking: chat.isWorking,
                connection: roster.connectionGeneration,
                refreshes: chat.refreshes,
                shows: watchedShows
            )
        ) { @MainActor in
            guard let pending else { return }
            switch pending.destination {
            case .decision:
                return
            case .latestSettledCard(let since, let afterShow):
                // Never resolve against stale cached rows from before Catch Up was tapped.
                if chat.shows <= afterShow {
                    await chat.load(target, from: roster)
                    guard !Task.isCancelled, notifications.pendingDecision == pending else { return }
                    guard chat.shows > afterShow else { return }
                }
                if let card = chat.latestSettledCard(since: since) {
                    notifications.pendingDecision = .init(target: pending.target, card: card)
                } else {
                    notifications.pendingDecision = nil
                }
            case .card(let card):
                guard loaded else { return }
                if chat.cardRow(card) != nil { return }
                let outcome = await chat.revealCardResult(card, target: target, from: roster)
                guard !Task.isCancelled, notifications.pendingDecision == pending else { return }
                // Only clear on a definitive miss; keep the link alive through busy/reconnect retries.
                if outcome == .missing {
                    notifications.pendingDecision = nil
                }
            }
        }
    }
}

extension View {
    /// A cold start can navigate before the gateway restores the waiting cards.
    /// Let the stack and the scrolling layout settle before choosing the row.
    @MainActor func revealDecision(_ row: String?, action: @escaping @MainActor (String) -> Void) -> some View {
        let notifications = PhoneNotifications.shared
        let pending = notifications.pendingDecision
        return task(id: RevealKey(pending: pending, row: row)) { @MainActor in
            guard let row, let pending else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard notifications.pendingDecision == pending else { return }
            action(row)
            notifications.pendingDecision = nil
        }
    }

    /// Pages older history when a push or Catch Up link points at a card earlier in the chat.
    @MainActor func revealPendingCard(target: ChatTarget, chat: ChatModel, roster: RosterModel) -> some View {
        modifier(RevealPendingCard(target: target, chat: chat, roster: roster))
    }
}
