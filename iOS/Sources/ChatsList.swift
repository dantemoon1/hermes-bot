import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Regular chats on the gateway's main profile, newest first in sections, as the Mac's
/// Chats sidebar: a row is the title and when, the preview where it says something the
/// title doesn't, and the blue dot.
struct ChatsList: View {
    let roster: RosterModel
    let open: (RegularChat) -> Void
    let details: (RegularChat, _ rename: Bool) -> Void
    let delete: (RegularChat) -> Void
    /// Opens the chat a branch made, which the roster has turned to.
    let branched: () -> Void
    let report: (_ what: String, _ why: String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        let sections = roster.regularSections
        if sections.isEmpty {
            ChatsStatus(roster: roster)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                        Text(section.group.title)
                            .font(.system(size: 14))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.leading, 20)
                            .padding(.top, index == 0 ? 0 : 18)
                            .padding(.bottom, 4)
                        ForEach(section.chats) { row($0, theme) }
                    }
                }
                .padding(.top, ListBars.gap)
                .padding(.bottom, ListBars.gap)
            }
        }
    }

    private func row(_ chat: RegularChat, _ theme: Theme) -> some View {
        let title = roster.rowTitle(for: chat)
        let preview = roster.rowPreview(for: chat)
        let waiting = roster.waitingText(for: ChatTarget(chat))
        let showsPreview = waiting != nil || !RosterModel.hidesDuplicatePreview(title: title, preview: preview)
        return Button { open(chat) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: title)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let when = chat.lastActive ?? chat.startedAt {
                        Text(RowTime.text(when))
                            .font(.system(size: 14))
                            .foregroundStyle(theme.secondaryText.opacity(0.8))
                    }
                }
                HStack(spacing: 8) {
                    Text(verbatim: showsPreview ? preview : " ")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if roster.showsDot(for: chat) {
                        Circle().fill(theme.unread).frame(width: 9, height: 9)
                            .accessibilityLabel(waiting == nil ? "Unread" : "Waiting for you")
                    } else if roster.isWorking(ChatTarget(chat)), waiting == nil {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 68)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListRowStyle())
        .contextMenu {
            ChatRowMenu(chat: chat, roster: roster, details: details, delete: delete, branched: branched, report: report)
        }
    }
}

/// Why there are no regular chats to show: being read, none yet, or what went wrong.
struct ChatsStatus: View {
    let roster: RosterModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        switch roster.regularChatsPhase {
        case .idle, .loading:
            ProgressView()
        case .unsupported:
            Text("This gateway doesn't list chats.")
                .font(.system(size: 15))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(32)
        case .failed(let why):
            VStack(spacing: 14) {
                Text(why)
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("Try Again") { Task { await roster.refreshRegularChats() } }
                    .buttonStyle(PrimaryButtonStyle())
                    .frame(width: 180)
            }
            .padding(32)
        case .loaded:
            Text("No chats yet")
                .font(.system(size: 15))
                .foregroundStyle(theme.secondaryText)
        }
    }
}

/// A list's row darkens a little while it is pressed.
struct ListRowStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Theme(scheme).hover.opacity(configuration.isPressed ? 1 : 0))
    }
}
