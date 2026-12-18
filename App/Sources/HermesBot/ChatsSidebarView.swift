import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Sidebar listing regular interactive conversations on the gateway's `default` profile,
/// grouped chronologically (`Pinned`, `Today`, `Yesterday`, `Previous 7 Days`, `Older`).
struct ChatsSidebarView: View {
    let roster: RosterModel
    let openSettings: () -> Void
    let search: () -> Void
    let rename: (RegularChat) -> Void
    let delete: (RegularChat) -> Void
    var report: (_ what: String, _ why: String) -> Void = { _, _ in }
    @Environment(\.isCovered) private var isCovered
    @Environment(\.openSpaces) private var openSpaces
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Spacer()
                RoundButton(symbol: "square.stack", label: "Spaces") { openSpaces(nil) }
                    .disabled(roster.phase != .loaded)
                RoundButton(symbol: "magnifyingglass", label: "Search", action: search)
                RoundButton(symbol: "square.and.pencil", label: "New Chat") {
                    roster.startNewRegularChat()
                }
                .disabled(roster.phase != .loaded || roster.regularChatsPhase == .unsupported)
            }
            .padding(.trailing, 16)
            .frame(height: 60)

            let sections = roster.regularSections
            if sections.isEmpty {
                Spacer(minLength: 0)
                emptyOrStatus(theme)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                            SidebarHeading(section.group.title)
                                .padding(.horizontal, 10)
                                .padding(.top, index == 0 ? 4 : 14)
                                .padding(.bottom, 5)
                            ForEach(section.chats) { chat in
                                let target = ChatTarget(chat)
                                let title = roster.rowTitle(for: chat)
                                let preview = roster.rowPreview(for: chat)
                                let waiting = roster.waitingText(for: target)
                                ChatRow(
                                    title: title,
                                    preview: waiting != nil || !RosterModel.hidesDuplicatePreview(title: title, preview: preview) ? preview : nil,
                                    waiting: waiting,
                                    isUnread: roster.showsDot(for: chat),
                                    isWorking: roster.isWorking(target),
                                    isSelected: roster.chatSelection == .chat(chat.id)
                                ) {
                                    roster.selectRegularChat(chat.id)
                                }
                                .contextMenu { menu(for: chat) }
                                .opacity(roster.regularState.deletingIDs.contains(chat.id) ? 0.4 : 1)
                                .disabled(roster.regularState.deletingIDs.contains(chat.id))
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }

            if !isCovered { ConnectionStatus(roster: roster) }
            SidebarFooter(gateway: roster.gatewayName, openSettings: openSettings) {
                ModeIconsToggle(roster: roster)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func emptyOrStatus(_ theme: Theme) -> some View {
        switch roster.regularChatsPhase {
        case .idle, .loading:
            ProgressView()
                .controlSize(.small)
                .padding(.bottom, 20)
        case .unsupported:
            Text("This gateway doesn't list regular chats.")
                .font(.system(size: 12.5))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        case .failed(let problem):
            VStack(spacing: 8) {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("Try Again") { Task { await roster.refreshRegularChats() } }
                    .controlSize(.small)
            }
            .padding(16)
        case .loaded:
            Text("No chats yet")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .padding(16)
        }
    }

    @ViewBuilder
    private func menu(for chat: RegularChat) -> some View {
        let title = roster.rowTitle(for: chat)
        if !roster.regularState.cannotMutate {
            let pinned = roster.isPinned(chat)
            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                act(pinned ? "Couldn't unpin \(title)" : "Couldn't pin \(title)") {
                    await roster.pinRegularChat(chat, !pinned)
                }
            }
            // By what was said, not by a question waiting, as for bots.
            if chat.isUnread {
                Button("Mark as Read", systemImage: "circlebadge") {
                    act("Couldn't mark \(title) as read") { await roster.markRegularChat(chat, unread: false) }
                }
            } else {
                Button("Mark as Unread", systemImage: "circlebadge.fill") {
                    act("Couldn't mark \(title) as unread") { await roster.markRegularChat(chat, unread: true) }
                }
            }
            Divider()
            Button("Rename", systemImage: "pencil") { rename(chat) }
        }
        if !roster.regularState.cannotBranch {
            Button("Branch Chat", systemImage: "arrow.triangle.branch") {
                act("Couldn't branch \(title)") { await roster.branchRegularChat(chat) }
            }
        }
        if !roster.regularState.cannotMutate {
            Button("Archive", systemImage: "archivebox") {
                act("Couldn't archive \(title)") { await roster.archiveRegularChat(chat) }
            }
            Divider()
            DeleteItem { delete(chat) }
        }
    }

    private func act(_ what: String, _ change: @escaping () async -> String?) {
        Task {
            guard let problem = await change() else { return }
            report(what, problem.hasPrefix("Couldn't save that. ") ? String(problem.dropFirst("Couldn't save that. ".count)) : problem)
        }
    }
}
