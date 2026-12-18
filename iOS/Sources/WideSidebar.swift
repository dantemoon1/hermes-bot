import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The wide layout's sidebar, as the Mac's: in Bots, the main bot's tile with the others and
/// the group chats under it, or their faces alone in a rail; in Chats, the regular chats in
/// their sections. Settings and the switch between the two are at its foot.
struct WideSidebar: View {
    let roster: RosterModel
    /// Faces only.
    let isRail: Bool
    /// The switch to Chats is there only once the gateway has said it lists them.
    let showsChats: Bool
    let open: (Route) -> Void
    let toggleRail: () -> Void
    let settings: () -> Void
    let search: () -> Void
    let savedShares: () -> Void
    let catchUp: () -> Void
    let spaces: () -> Void
    let newBot: () -> Void
    let newGroup: () -> Void
    let newChat: () -> Void
    let botMenu: (Bot) -> BotRowMenu
    let groupMenu: (GroupChat) -> GroupRowMenu
    let chatMenu: (RegularChat) -> ChatRowMenu
    @Environment(\.colorScheme) private var scheme

    private let metrics = SidebarMetrics.touch

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if roster.appMode == .chats, roster.phase == .loaded {
                chats(theme)
            } else if isRail {
                rail(theme).transition(.opacity)
            } else {
                bots(theme).transition(.opacity)
            }
        }
        .frame(maxHeight: .infinity)
        .background(theme.sidebar.ignoresSafeArea())
    }

    private func looks(of group: GroupChat) -> [AvatarLook] {
        group.members.compactMap { roster.look(ofMember: $0.id, in: group) }
    }

    private func isSelected(_ bot: Bot) -> Bool { roster.selectedID == bot.id && roster.showingGroup == nil }

    /// Group chats are there, or could be: the gateway has them, and bots enough for one.
    private var showsGroups: Bool {
        roster.offersGroups && (!roster.groups.isEmpty || canMakeGroup)
    }

    private var canMakeGroup: Bool { roster.seatableBots.count >= GroupSupport.fewestMembers }

    private func mainTile(_ main: Bot, isCompact: Bool) -> some View {
        MainBotTile(
            title: main.title, look: roster.look(for: main), preview: roster.rowPreview(for: main), waiting: roster.waitingText(for: main),
            isUnread: roster.showsDot(for: main), work: roster.work(of: main), isSelected: isSelected(main), isCompact: isCompact, metrics: metrics
        ) { open(.bot(main.id)) }
            .contextMenu { botMenu(main) }
    }

    /// The search and new buttons at the sidebar's top.
    private func top(_ new: (symbol: String, label: String, action: () -> Void)?) -> some View {
        GlassEffectContainer {
            HStack(spacing: 10) {
                if roster.appMode == .bots {
                    RoundButton(symbol: "square.stack", label: "Spaces", action: spaces)
                }
                Spacer()
                RoundButton(symbol: "magnifyingglass", label: "Search", action: search)
                if let new { RoundButton(symbol: new.symbol, label: new.label, action: new.action) }
            }
        }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private func foot() -> some View {
        SidebarFooter(gateway: roster.gatewayName, metrics: metrics, openSettings: settings) {
            if showsChats || roster.appMode == .chats { toggle }
        }
    }

    private var toggle: some View {
        ModeIconsToggle(
            showsBots: roster.appMode == .bots, botsNeedAttention: roster.botsNeedAttention,
            chatsNeedAttention: roster.chatsNeedAttention, metrics: metrics
        ) { roster.appMode = $0 ? .bots : .chats }
            .sensoryFeedback(.selection, trigger: roster.appMode)
    }

    private func bots(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            // Not offered at all on a gateway found unable to make bots.
            top(roster.cannotMakeBots || roster.phase != .loaded ? nil : ("plus", "New Bot", newBot))
            SavedSharesButton(open: savedShares)
            CatchUpButton(roster: roster, open: catchUp)
            if let main = roster.mainBot {
                mainTile(main, isCompact: false)
                    .padding(.bottom, 14)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(roster.otherBots) { bot in
                        BotRow(
                            title: bot.title, look: roster.look(for: bot), preview: roster.rowPreview(for: bot), waiting: roster.waitingText(for: bot),
                            isUnread: roster.showsDot(for: bot), work: roster.work(of: bot), isSelected: isSelected(bot), metrics: metrics
                        ) { open(.bot(bot.id)) }
                            .contextMenu { botMenu(bot) }
                            // Going: no longer something to pick or ask twice about.
                            .opacity(roster.deleting.contains(bot.id) ? 0.4 : 1)
                            .disabled(roster.deleting.contains(bot.id))
                    }
                    if showsGroups {
                        HStack(spacing: 0) {
                            SidebarHeading("Group Chats", metrics: metrics)
                            Spacer()
                            Button(action: newGroup) {
                                Image(systemName: "plus")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(theme.secondaryText)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New Group Chat")
                            .disabled(!canMakeGroup)
                            .opacity(canMakeGroup ? 1 : 0.4)
                        }
                        .padding(.leading, 12)
                        .padding(.top, 10)
                        ForEach(roster.groups) { group in
                            GroupRow(
                                name: ShownText.visible(group.name, oneLine: true), looks: looks(of: group), preview: roster.rowPreview(for: group),
                                isWaiting: roster.isWaiting(group), isUnread: roster.showsDot(for: group),
                                isSelected: roster.showingGroup?.id == group.id, metrics: metrics
                            ) { open(.group(group.id)) }
                                .contextMenu { groupMenu(group) }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .overlay(alignment: .bottom) { fade(theme) }
            status(theme)
            foot()
        }
    }

    /// What scrolls goes out of sight softly above the foot.
    private func fade(_ theme: Theme) -> some View {
        LinearGradient(colors: [theme.sidebar.opacity(0), theme.sidebar], startPoint: .top, endPoint: .bottom)
            .frame(height: 10)
            .allowsHitTesting(false)
    }

    /// The bots being read, or why they could not be.
    @ViewBuilder
    private func status(_ theme: Theme) -> some View {
        switch roster.phase {
        case .loaded, .needsSetup:
            EmptyView()
        case .loading:
            if roster.bots.isEmpty { ProgressView().padding(.bottom, 20) }
        case .failed(let why):
            VStack(spacing: 14) {
                Text(why)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Group {
                    if roster.signInHasEnded {
                        Button("Sign In…") { Task { await roster.signInAgain() } }
                            .disabled(roster.isCheckingSignIn)
                    } else {
                        Button("Try Again") { Task { await roster.load() } }
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(width: 160)
            }
            .padding(16)
        }
    }

    private func rail(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 8)
            if let main = roster.mainBot {
                mainTile(main, isCompact: true)
                theme.hairline.frame(width: 40, height: 1)
                    .padding(.vertical, 12)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(roster.otherBots) { bot in
                        RailFace(
                            title: bot.title, look: roster.look(for: bot), preview: roster.rowPreview(for: bot), waiting: roster.waitingText(for: bot),
                            isUnread: roster.showsDot(for: bot), work: roster.work(of: bot), isSelected: isSelected(bot), metrics: metrics
                        ) { open(.bot(bot.id)) }
                            .contextMenu { botMenu(bot) }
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
                                isUnread: roster.showsDot(for: group), isSelected: roster.showingGroup?.id == group.id, metrics: metrics
                            ) { open(.group(group.id)) }
                                .contextMenu { groupMenu(group) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .bottom) { fade(theme) }
            VStack(spacing: 2) {
                CatchUpButton(roster: roster, compact: true, open: catchUp)
                RailButton(symbol: "square.stack", label: "Spaces", metrics: metrics, action: spaces)
                RailButton(symbol: "sidebar.left", label: "Expand Sidebar", metrics: metrics, action: toggleRail)
                if showsChats {
                    RailButton(symbol: "bubble.left.and.bubble.right", label: "Chats", metrics: metrics) { roster.appMode = .chats }
                        .overlay(alignment: .topTrailing) {
                            if roster.chatsNeedAttention {
                                Circle().fill(theme.unread).frame(width: 7, height: 7)
                                    .offset(x: -5, y: 7)
                                    .allowsHitTesting(false)
                                    .accessibilityLabel("Unread chats")
                            }
                        }
                }
                RailButton(symbol: "magnifyingglass", label: "Search", metrics: metrics, action: search)
                if !roster.cannotMakeBots {
                    RailButton(symbol: "plus", label: "New Bot", metrics: metrics, action: newBot)
                        .disabled(roster.phase != .loaded)
                }
                Button(action: settings) {
                    GatewayBadge(metrics: metrics)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(roster.gatewayName.map { "Settings, gateway \($0)" } ?? "Settings")
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .clearOfWindowButtons(.top)
    }

    private func chats(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            top(roster.regularChatsPhase == .unsupported ? nil : ("square.and.pencil", "New Chat", newChat))
            let sections = roster.regularSections
            if sections.isEmpty {
                ChatsStatus(roster: roster)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                            SidebarHeading(section.group.title, metrics: metrics)
                                .padding(.horizontal, 10)
                                .padding(.top, index == 0 ? 4 : 14)
                                .padding(.bottom, 5)
                            ForEach(section.chats) { chat in
                                let title = roster.rowTitle(for: chat)
                                let preview = roster.rowPreview(for: chat)
                                let waiting = roster.waitingText(for: ChatTarget(chat))
                                ChatRow(
                                    title: title, preview: waiting != nil || !RosterModel.hidesDuplicatePreview(title: title, preview: preview) ? preview : nil,
                                    waiting: waiting, isUnread: roster.showsDot(for: chat), isWorking: roster.isWorking(ChatTarget(chat)),
                                    isSelected: roster.chatSelection == .chat(chat.id), metrics: metrics
                                ) { open(.chat(chat.id)) }
                                    .contextMenu { chatMenu(chat) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .overlay(alignment: .bottom) { fade(theme) }
            }
            foot()
        }
    }
}
