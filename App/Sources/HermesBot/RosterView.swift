import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct RosterView: View {
    let roster: RosterModel
    let openSettings: () -> Void
    let newBot: () -> Void
    let search: () -> Void
    let rename: (Bot) -> Void
    let delete: (Bot) -> Void
    var newGroup: () -> Void = {}
    var renameGroup: (GroupChat) -> Void = { _ in }
    var deleteGroup: (GroupChat) -> Void = { _ in }
    /// Shown as a rail of faces only (⌘B).
    var isCompact = false
    var toggleCompact: () -> Void = {}
    /// Says what change from a row's menu did not stay, and why.
    var report: (_ what: String, _ why: String) -> Void = { _, _ in }
    @Environment(\.openSpaces) private var openSpaces
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var isCovered
    /// A menu is open, a face's own or one of the menu bar's.
    @State private var hasMenuOpen = false

    /// How wide the roster is, open and as a rail. The rail's width is the reference's.
    static let width: CGFloat = 264
    static let compactWidth: CGFloat = 88

    var body: some View {
        Group {
            if isCompact { rail(Theme(scheme)) } else { full(Theme(scheme)) }
        }
        .hoverCards(isHidden: isCovered || hasMenuOpen)
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in hasMenuOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in hasMenuOpen = false }
    }

    /// A bot's menu, as the reference's: Pin, Mark as Unread, Rename Bot, Delete. The main
    /// bot is already at the top and can't be deleted, so it has neither.
    @ViewBuilder
    private func menu(for bot: Bot) -> some View {
        if !roster.cannotEditBots {
            if !bot.isDefault {
                let pinned = roster.isPinned(bot)
                Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                    act(pinned ? "Couldn't unpin \(bot.title)" : "Couldn't pin \(bot.title)") { await roster.pin(bot, !pinned) }
                }
            }
            if roster.unread.contains(bot.id) {
                Button("Mark as Read", systemImage: "circlebadge") { act("Couldn't mark \(bot.title) as read") { await roster.markAsRead(bot) } }
            } else {
                Button("Mark as Unread", systemImage: "circlebadge.fill") { act("Couldn't mark \(bot.title) as unread") { await roster.markAsUnread(bot) } }
            }
            Divider()
            Button("Rename Bot", systemImage: "pencil") { rename(bot) }
        }
        if !bot.isDefault, !roster.cannotDeleteBots {
            if !roster.cannotEditBots { Divider() }
            DeleteItem { delete(bot) }
        }
    }

    private func act(_ what: String, _ change: @escaping () async -> String?) {
        Task {
            guard let problem = await change() else { return }
            // The title already says what did not stay.
            report(what, problem.hasPrefix("Couldn't save that. ") ? String(problem.dropFirst("Couldn't save that. ".count)) : problem)
        }
    }

    private func looks(of group: GroupChat) -> [AvatarLook] {
        group.members.compactMap { roster.bot(in: $0) }.map { roster.look(for: $0) }
    }

    @ViewBuilder
    private func menu(for group: GroupChat) -> some View {
        if roster.isUnread(group) {
            Button("Mark as Read", systemImage: "circlebadge") { roster.mark(group, unread: false) }
        } else {
            Button("Mark as Unread", systemImage: "circlebadge.fill") { roster.mark(group, unread: true) }
        }
        Button("Rename Group", systemImage: "pencil") { renameGroup(group) }
        Divider()
        DeleteItem { deleteGroup(group) }
    }

    private func mainTile(_ main: Bot) -> some View {
        MainBotTile(
            title: main.title, look: roster.look(for: main), preview: roster.rowPreview(for: main),
            waiting: roster.waitingText(for: main),
            isUnread: roster.showsDot(for: main), work: roster.work(of: main),
            isSelected: roster.selectedID == main.id && roster.showingGroup == nil, isCompact: isCompact
        ) {
            roster.selectedID = main.id
        }
        .contextMenu { menu(for: main) }
    }

    /// The roster as faces only, in a narrow rail: the main bot, a line, the others, and
    /// the window's few buttons at the foot.
    private func rail(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            // Room for the window's buttons.
            Color.clear.frame(height: 46)
            if let main = roster.mainBot {
                mainTile(main)
                theme.hairline.frame(width: 40, height: 1)
                    .padding(.vertical, 12)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(roster.otherBots) { bot in
                        RailFace(
                            title: bot.title, look: roster.look(for: bot), preview: roster.rowPreview(for: bot), waiting: roster.waitingText(for: bot),
                            isUnread: roster.showsDot(for: bot), work: roster.work(of: bot), isSelected: roster.selectedID == bot.id && roster.showingGroup == nil
                        ) {
                            roster.selectedID = bot.id
                        }
                        .contextMenu { menu(for: bot) }
                        .opacity(roster.deleting.contains(bot.id) ? 0.4 : 1)
                        .disabled(roster.deleting.contains(bot.id))
                    }
                    // The group chats, under a line as the bots are under the main one.
                    if roster.offersGroups, !roster.groups.isEmpty {
                        theme.hairline.frame(width: 40, height: 1)
                            .padding(.vertical, 8)
                        ForEach(roster.groups) { group in
                            GroupRailFace(
                                name: ShownText.visible(group.name, oneLine: true), looks: looks(of: group), preview: roster.rowPreview(for: group),
                                isUnread: roster.showsDot(for: group),
                                isSelected: roster.showingGroup?.id == group.id
                            ) {
                                roster.show(group)
                            }
                            .contextMenu { menu(for: group) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            if case .loading = roster.phase, roster.bots.isEmpty {
                ProgressView().controlSize(.small).padding(.bottom, 20)
            }
            VStack(spacing: 6) {
                if !isCovered, roster.connectionIssue != nil { ConnectionStatus(roster: roster, compact: true) }
                RailButton(symbol: "sidebar.left", label: "Expand Sidebar", action: toggleCompact)
                RailButton(symbol: "bubble.left.and.bubble.right", label: "Chats (⌃⇥)") {
                    roster.appMode = .chats
                }
                .overlay(alignment: .topTrailing) {
                    if roster.chatsNeedAttention {
                        Circle().fill(theme.unread).frame(width: 7, height: 7)
                            .offset(x: -5, y: 5)
                            .allowsHitTesting(false)
                            .accessibilityLabel("Unread chats")
                    }
                }
                RailButton(symbol: "square.stack", label: "Spaces") { openSpaces(nil) }
                    .disabled(roster.phase != .loaded)
                RailButton(symbol: "magnifyingglass", label: "Search", action: search)
                if !roster.cannotMakeBots {
                    RailButton(symbol: "plus", label: "New Bot", action: newBot)
                        .disabled(roster.phase != .loaded)
                }
                Button(action: openSettings) { GatewayBadge() }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                    .help(roster.gatewayName.map { "Settings, \($0)" } ?? "Settings")
                    .accessibilityLabel(roster.gatewayName.map { "Settings, gateway \($0)" } ?? "Settings")
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
    }

    private func full(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Spacer()
                RoundButton(symbol: "square.stack", label: "Spaces") { openSpaces(nil) }
                    .disabled(roster.phase != .loaded)
                RoundButton(symbol: "magnifyingglass", label: "Search", action: search)
                // Not offered at all on a gateway found unable to make bots.
                if !roster.cannotMakeBots {
                    RoundButton(symbol: "plus", label: "New Bot", action: newBot)
                        .disabled(roster.phase != .loaded)
                }
            }
            .padding(.trailing, 16)
            .frame(height: 60)

            if let main = roster.mainBot {
                mainTile(main)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    if roster.phase == .loaded, roster.mainBot != nil, roster.otherBots.isEmpty, !roster.cannotMakeBots {
                        Button(action: newBot) {
                            HStack(spacing: 10) {
                                HStack(spacing: -5) {
                                    ForEach(BotStarter.allCases.prefix(3)) { BotAvatar($0.look, size: 22) }
                                }
                                Text("Add a bot").fontWeight(.medium)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(theme.secondaryText)
                            }
                            .padding(12).background(theme.raised, in: .rect(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
                        }.buttonStyle(.plain).padding(.horizontal, 12)
                    }
                    ForEach(roster.otherBots) { bot in
                        BotRow(
                            title: bot.title, look: roster.look(for: bot), preview: roster.rowPreview(for: bot),
                            waiting: roster.waitingText(for: bot),
                            isUnread: roster.showsDot(for: bot), work: roster.work(of: bot), isSelected: roster.selectedID == bot.id && roster.showingGroup == nil
                        ) {
                            roster.selectedID = bot.id
                        }
                        .contextMenu { menu(for: bot) }
                        // Going: no longer something to pick or ask twice about.
                        .opacity(roster.deleting.contains(bot.id) ? 0.4 : 1)
                        .disabled(roster.deleting.contains(bot.id))
                    }
                    // Group chats: a section of their own under the bots, where the gateway
                    // has them and there are bots enough to make one.
                    if roster.offersGroups, !roster.groups.isEmpty || roster.seatableBots.count >= GroupSupport.fewestMembers {
                        HStack(spacing: 0) {
                            SidebarHeading("Group Chats")
                            Spacer()
                            WhenHovered { isHovered in
                                Button(action: newGroup) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                                        .frame(width: 24, height: 24)
                                        .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                                        .contentShape(Circle())
                                }
                            }
                            .buttonStyle(.plain)
                            .help("New Group Chat")
                            .accessibilityLabel("New Group Chat")
                            .disabled(roster.phase != .loaded || roster.seatableBots.count < GroupSupport.fewestMembers)
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 6)
                        .padding(.top, 14)
                        .padding(.bottom, 2)
                        ForEach(roster.groups) { group in
                            GroupRow(
                                name: ShownText.visible(group.name, oneLine: true), looks: looks(of: group), preview: roster.rowPreview(for: group),
                                isUnread: roster.showsDot(for: group),
                                isSelected: roster.showingGroup?.id == group.id
                            ) {
                                roster.show(group)
                            }
                            .contextMenu { menu(for: group) }
                        }
                    }
                }
                .padding(.horizontal, 8)
            }

            switch roster.phase {
            case .loaded, .needsSetup:
                EmptyView()
            case .loading:
                if roster.bots.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.bottom, 20)
                }
            case .failed(let problem):
                VStack(spacing: 8) {
                    Text(problem)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                    if roster.signInHasEnded {
                        Button("Sign In…") { Task { await roster.signInAgain() } }
                            .controlSize(.small)
                            .disabled(roster.isCheckingSignIn)
                    } else {
                        Button("Try Again") { Task { await roster.load() } }
                            .controlSize(.small)
                    }
                }
                .padding(16)
            }

            if !isCovered { ConnectionStatus(roster: roster) }
            SidebarFooter(gateway: roster.gatewayName, openSettings: openSettings) {
                ModeIconsToggle(roster: roster)
            }
        }
    }
}

struct RoundButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        WhenHovered { isHovered in
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.text)
                    .centred(symbol: symbol, size: 14)
                    .frame(width: 34, height: 34)
                    .background(isHovered ? theme.controlHover : theme.control, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .shadow(color: theme.floatShadow, radius: 6, y: 2)
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

extension ModeIconsToggle {
    init(roster: RosterModel) {
        self.init(
            showsBots: roster.appMode == .bots, botsNeedAttention: roster.botsNeedAttention, chatsNeedAttention: roster.chatsNeedAttention
        ) { roster.appMode = $0 ? .bots : .chats }
    }
}

struct ConnectionStatus: View {
    let roster: RosterModel
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            switch roster.connectionIssue {
            case .reconnecting:
                ProgressView().controlSize(.small).accessibilityLabel("Reconnecting")
                if !compact { Text("Reconnecting…") }
            case .offline:
                if !compact { Text("Can’t reach Hermes") }
                Button {
                    Task { await roster.retryConnection() }
                } label: {
                    if compact { Image(systemName: "arrow.clockwise").frame(width: 32, height: 32) }
                    else { Text("Try Again") }
                }
                .buttonStyle(.borderless).foregroundStyle(Theme(scheme).unread)
                .fontWeight(.medium).help("Can’t reach Hermes. Try Again")
                .accessibilityLabel("Can’t reach Hermes. Try Again")
            case nil: EmptyView()
            }
        }.font(.system(size: 12)).foregroundStyle(Theme(scheme).secondaryText)
    }
}
