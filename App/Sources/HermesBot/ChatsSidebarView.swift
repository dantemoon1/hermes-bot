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
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Spacer()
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
                            Text(section.group.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.secondaryText)
                                .padding(.horizontal, 10)
                                .padding(.top, index == 0 ? 4 : 14)
                                .padding(.bottom, 5)
                            ForEach(section.chats) { chat in
                                let target = ChatTarget(chat)
                                ChatRow(
                                    title: roster.rowTitle(for: chat),
                                    preview: roster.rowPreview(for: chat),
                                    waiting: roster.waitingText(for: target),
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

            HStack(spacing: 4) {
                WhenHovered { isHovered in
                    Button(action: openSettings) {
                        HStack(spacing: 10) {
                            GatewayBadge()
                            Text(roster.gatewayName ?? "Settings")
                                .font(.system(size: 14))
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46)
                        .background(theme.surface.opacity(isHovered ? 0.55 : 0), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(roster.gatewayName.map { "Settings, gateway \($0)" } ?? "Settings")
                .help("Settings")

                ModeIconsToggle(roster: roster)
            }
            .padding(.horizontal, 8)
            .frame(height: 58)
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
            if roster.showsDot(for: chat) {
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
            Button("Delete", systemImage: "trash", role: .destructive) { delete(chat) }
        }
    }

    private func act(_ what: String, _ change: @escaping () async -> String?) {
        Task {
            guard let problem = await change() else { return }
            report(what, problem.hasPrefix("Couldn't save that. ") ? String(problem.dropFirst("Couldn't save that. ".count)) : problem)
        }
    }
}

private struct ChatRow: View {
    let title: String
    let preview: String
    var waiting: String?
    let isUnread: Bool
    let isWorking: Bool
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.text)
                    if waiting != nil || !RosterModel.hidesDuplicatePreview(title: title, preview: preview) {
                        Text(preview)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(waiting == nil ? "Unread" : "Waiting for you")
                } else if isWorking && waiting == nil {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(.trailing, 2)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 52)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(theme.surface.opacity(isSelected ? 1 : isHovered ? 0.55 : 0))
                    .animation(.easeOut(duration: 0.15), value: isHovered)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
