import Foundation
import HermesKit

/// One row per conversation. The roster already owns both read marks and open
/// questions, including changes made on another device. Viewing this list never
/// opens a session, creates a room, or advances either kind of read mark.
public struct CatchUpItem: Identifiable, Sendable {
    public enum Conversation: Sendable {
        case bot(Bot)
        case group(GroupChat)
    }

    public enum Section: Int, CaseIterable, Sendable {
        case decision, update, working
    }

    public let conversation: Conversation
    public let section: Section
    /// For an update: the newest order, booking, email or event card with a result since
    /// the chat was read, so the row can open on it. Only from a chat already read in.
    public fileprivate(set) var cardReference: String? = nil
    private let date: Date

    public var id: PushTarget {
        switch conversation {
        case .bot(let bot): .bot(bot.id)
        case .group(let group): .group(group.id)
        }
    }

    /// An open question also counts as work, and a turn can move the unread
    /// mark before it finishes. Don't present either as a completed result.
    fileprivate init?(_ conversation: Conversation, waiting: Bool, workingSince: Date?, unread: @autoclosure () -> Bool) {
        self.conversation = conversation
        if waiting { section = .decision }
        else if workingSince != nil { section = .working }
        else if unread() { section = .update }
        else { return nil }
        switch conversation {
        case .bot(let bot): date = workingSince ?? bot.chat?.lastActive ?? .distantPast
        case .group(let group): date = workingSince ?? group.updatedAt ?? .distantPast
        }
    }

    fileprivate static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.section != rhs.section { return lhs.section.rawValue < rhs.section.rawValue }
        return lhs.date > rhs.date
    }
}

extension RosterModel {
    public var catchUp: [CatchUpItem] {
        guard phase == .loaded, !showsSetup, !signInHasEnded else { return [] }
        var items = bots.compactMap { bot -> CatchUpItem? in
            guard !deleting.contains(bot.id) else { return nil }
            let chat = chats[bot.id]
            var item = CatchUpItem(.bot(bot), waiting: isWaiting(bot), workingSince: chat?.workBegan,
                                   unread: unread.contains(bot.id))
            if item?.section == .update, let chat {
                item?.cardReference = chat.latestSettledCard(since: readMark(of: bot.id))
            }
            return item
        }
        if offersGroups {
            for group in groups {
                let room = groupState.rooms[group.id]
                let began = room?.isStopping == true ? nil : room?.workBegan
                if let item = CatchUpItem(.group(group), waiting: isWaiting(group), workingSince: began, unread: isUnread(group)) {
                    items.append(item)
                }
            }
        }
        return items.sorted(by: CatchUpItem.precedes)
    }

    /// Resolve words only in the sheet. Approvals, connection and credential
    /// requests keep the same short descriptions as the roster.
    public func catchUpPreview(for item: CatchUpItem) -> String {
        switch item.conversation {
        case .bot(let bot):
            let chat = chats[bot.id]
            switch item.section {
            case .decision:
                if let questions = chat?.questions, let asked = questions.open.first,
                   case .clarify(let prompt) = asked.question.kind {
                    let place = questions.progress(of: asked).place
                    if prompt.questions.indices.contains(place) { return prompt.questions[place].text }
                }
                return waitingText(for: bot) ?? "Waiting for your answer"
            case .working:
                return chat?.progress?.steps.last?.title ?? "Working…"
            case .update:
                let preview = rowPreview(for: bot)
                return preview.isEmpty ? "Unread message" : preview
            }
        case .group(let group):
            if item.section == .update, groupState.rooms[group.id]?.lastSaidSeq ?? 0 == 0 {
                return "Unread message"
            }
            if item.section == .working, groupState.rooms[group.id]?.status.work.contains(where: { $0.status == "running" }) != true {
                return "Working…"
            }
            return rowPreview(for: group)
        }
    }
}
