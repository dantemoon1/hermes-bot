import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A bot's menu from its row in the list or the sidebar, or its face in the rail.
struct BotRowMenu: View {
    let bot: Bot
    let roster: RosterModel
    let details: (Bot, _ rename: Bool) -> Void
    let delete: (Bot) -> Void
    let report: (_ what: String, _ why: String) -> Void

    var body: some View {
        if !roster.cannotEditBots {
            if !bot.isDefault {
                let pinned = roster.isPinned(bot)
                Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                    Task { if let why = await roster.pin(bot, !pinned) { report("Couldn't \(pinned ? "unpin" : "pin") \(bot.title)", why) } }
                }
            }
            if roster.unread.contains(bot.id) {
                Button("Mark as Read", systemImage: "message") {
                    Task { if let why = await roster.markAsRead(bot) { report("Couldn't mark \(bot.title) as read", why) } }
                }
            } else {
                Button("Mark as Unread", systemImage: "message.badge") {
                    Task { if let why = await roster.markAsUnread(bot) { report("Couldn't mark \(bot.title) as unread", why) } }
                }
            }
            Divider()
            Button("Rename Bot", systemImage: "pencil") { details(bot, true) }
        }
        Button("Bot Details", systemImage: "info.circle") { details(bot, false) }
        if !bot.isDefault, !roster.cannotDeleteBots {
            Divider()
            Button(role: .destructive) { delete(bot) } label: {
                Label { Text("Delete") } icon: { Image.destructive("trash") }
            }
        }
    }
}

/// A group chat's, from its row.
struct GroupRowMenu: View {
    let group: GroupChat
    let roster: RosterModel
    let details: (GroupChat, _ rename: Bool) -> Void
    let delete: (GroupChat) -> Void

    var body: some View {
        if roster.isUnread(group) {
            Button("Mark as Read", systemImage: "message") { roster.mark(group, unread: false) }
        } else {
            Button("Mark as Unread", systemImage: "message.badge") { roster.mark(group, unread: true) }
        }
        Divider()
        Button("Rename Group", systemImage: "pencil") { details(group, true) }
        Button("Group Details", systemImage: "info.circle") { details(group, false) }
        Divider()
        Button(role: .destructive) { delete(group) } label: {
            Label { Text("Delete") } icon: { Image.destructive("trash") }
        }
    }
}

/// A regular chat's, from its row.
struct ChatRowMenu: View {
    let chat: RegularChat
    let roster: RosterModel
    let details: (RegularChat, _ rename: Bool) -> Void
    let delete: (RegularChat) -> Void
    /// Opens the chat a branch made, which the roster has turned to.
    let branched: () -> Void
    let report: (_ what: String, _ why: String) -> Void

    var body: some View {
        let state = roster.regularState
        let title = roster.rowTitle(for: chat)
        if !state.cannotMutate {
            let pinned = roster.isPinned(chat)
            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                act(pinned ? "Couldn't unpin \(title)" : "Couldn't pin \(title)") { await roster.pinRegularChat(chat, !pinned) }
            }
            // By what was said, not by a question waiting, as for bots.
            if chat.isUnread {
                Button("Mark as Read", systemImage: "message") {
                    act("Couldn't mark \(title) as read") { await roster.markRegularChat(chat, unread: false) }
                }
            } else {
                Button("Mark as Unread", systemImage: "message.badge") {
                    act("Couldn't mark \(title) as unread") { await roster.markRegularChat(chat, unread: true) }
                }
            }
            Divider()
            Button("Rename", systemImage: "pencil") { details(chat, true) }
        }
        if !state.cannotBranch {
            Button("Branch", systemImage: "arrow.triangle.branch") {
                act("Couldn't branch \(title)", then: branched) { await roster.branchRegularChat(chat) }
            }
        }
        Button("Chat Details", systemImage: "info.circle") { details(chat, false) }
        if !state.cannotMutate {
            Button("Archive", systemImage: "archivebox") {
                act("Couldn't archive \(title)") { await roster.archiveRegularChat(chat) }
            }
            Divider()
            Button(role: .destructive) { delete(chat) } label: {
                Label { Text("Delete") } icon: { Image.destructive("trash") }
            }
        }
    }

    private func act(_ what: String, then done: (() -> Void)? = nil, _ change: @escaping () async -> String?) {
        Task {
            guard let problem = await change() else {
                done?()
                return
            }
            report(what, problem.hasPrefix("Couldn't save that. ") ? String(problem.dropFirst("Couldn't save that. ".count)) : problem)
        }
    }
}
