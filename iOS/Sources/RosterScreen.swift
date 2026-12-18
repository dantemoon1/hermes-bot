import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Where the stack can go from the lists: a bot's chat, a group chat, a regular chat, or a
/// new chat not yet made, whose screen stays as it becomes a chat.
enum Route: Hashable {
    case bot(Bot.ID)
    case group(String)
    case chat(String)
    case draft(UUID)
}

/// The new chats opened from the lists, by route: the model each was opened on, and the
/// chat it became once its first message made one.
@MainActor @Observable
final class DraftRoutes {
    var models: [UUID: ChatModel] = [:]
    var became: [UUID: String] = [:]
}

/// The lists, Bots or Chats as the pill at their foot says. In Bots, the main bot first,
/// each with the last thing said and when, and a tap opens the bot's one chat; in Chats,
/// regular conversations on the gateway's main profile, newest first.
struct RosterScreen: View {
    let roster: RosterModel
    /// Something over the whole roster (the wait for the gateway's provider answer): no chat
    /// under it is looked at.
    var covered = false
    @State private var path: [Route] = []
    @State private var drafts = DraftRoutes()
    /// How far a phone's lists are turned from Bots to Chats.
    @State private var modeTurn = ModeTurn()
    @State private var spacePreviews = SpacePreviews()
    @State private var sheet: Sheet?
    @State private var selectedSpace: SpacePanel?
    /// The sheet presented: `sheet`, unless the palette is what shows for it.
    @State private var presented: Sheet?
    /// What is typed in search, and what was being typed in as the palette opened, which
    /// gets the caret back.
    @State private var searchedFor = ""
    @State private var typedIn: UIResponder?
    @State private var searchOpens = 0
    @State private var deleting: Bot?
    @State private var deletingChat: RegularChat?
    @State private var deletingGroup: GroupChat?
    /// The chat tapped that the gateway is being asked for.
    @State private var lookingFor: PushTarget?
    /// One that is not there yet.
    @State private var waitingFor: PushTarget?
    /// A change from a row's menu that did not stay: what it was, and why.
    @State private var problem: (what: String, why: String)?
    /// Details asked for from a row's menu or search, taken by the chat's name pill.
    @State private var detailsAsk = DetailsAsk()
    private let notifications = PhoneNotifications.shared

    /// How wide the window is, for how much of the sidebar there is room for.
    @State private var width: CGFloat = 0
    /// In the wide layout: the bots shown as a rail of faces, and the chats' sidebar put
    /// away, as the Mac's, each by itself.
    @AppStorage("compactSidebar") private var compactsBots = false
    @AppStorage("hideChatsSidebar") private var hidesChats = false
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical

    /// The wide layout: room both ways, as on an iPad or the Duo open.
    private var isWide: Bool { horizontal == .regular && vertical == .regular }

    private enum Sheet: String, Identifiable {
        case settings, newBot, newGroup, search, savedShares, catchUp, spaces, newSpace, spaceDetail
        var id: String { rawValue }
    }
    /// Whether a notification tapped waits for what is over the lists to go.
    private var holdsTapped: Bool { covered || sheet == .newBot || sheet == .newGroup }
    @Environment(\.colorScheme) private var scheme
    /// None where the lists are shown on their own, as in tests.
    @Environment(PushModel.self) private var push: PushModel?
    @Environment(\.scenePhase) private var scenePhase
    /// The window is the one in use: on an iPad another app's can be, beside or over it,
    /// with this one's scene active all the while.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        VStack(spacing: 0) {
            if presented == nil { ConnectionNotice(roster: roster) }
            kept(inStep: asking(laidOut(Theme(scheme))))
        }
        .environment(\.spacePreviews, spacePreviews)
        #if DEBUG && targetEnvironment(simulator)
        .task(id: roster.phase) {
            guard roster.gatewayIsFixed, roster.phase == .loaded,
                  ProcessInfo.processInfo.arguments.contains("-HermieSpacesFixture") else { return }
            if isWide { sheet = .spaces } else { modeTurn.select(.spaces, on: roster) }
        }
        #endif
        .onAppear {
            roster.onSignOutCacheScope = { [spacePreviews] scope in
                spacePreviews.clearDisk(for: scope)
            }
        }
        .onChange(of: roster.loadCount) {
            // Immediately detach the previous gateway's disk scope so nothing reads or writes across servers.
            spacePreviews.setScope(nil)
            spacePreviews.clear()
        }
        .task(id: roster.phase == .loaded ? "\(roster.loadCount):\(roster.connectionGeneration)" : nil) {
            guard roster.phase == .loaded else {
                spacePreviews.setScope(nil)
                return
            }
            let load = roster.loadCount
            let gen = roster.connectionGeneration
            let scope = await roster.gatewayCacheScope()
            guard !Task.isCancelled, roster.phase == .loaded,
                  roster.loadCount == load, roster.connectionGeneration == gen else { return }
            spacePreviews.setScope(scope)
        }
        .environment(\.isWide, isWide)
        .environment(\.isCovered, isCovered)
        .environment(\.openSpace, { panel in
            selectedSpace = panel
            sheet = .spaceDetail
        })
    }

    /// The wide layout's search is the Mac's palette, over the window; a phone's is a sheet.
    private var showsPalette: Bool { isWide && sheet == .search }

    private func laidOut(_ theme: Theme) -> some View {
        // One stack in both layouts, so the chat showing is never made again as a window
        // changes shape: what is typed, found, asked and scrolled to in it stays.
        HStack(spacing: 0) {
            if isWide, sidebar != .hidden {
                HStack(spacing: 0) {
                    wideSidebar
                        .frame(width: sidebar.width)
                        .ignoresSafeArea(.keyboard)
                    theme.hairline.frame(width: 1).ignoresSafeArea()
                }
                .transition(.move(edge: .leading))
            }
            stack(theme)
                .environment(\.hiddenSidebar, isWide && sidebar == .hidden ? hiddenSidebar : nil)
            if showsPane {
                HStack(spacing: 0) {
                    theme.hairline.frame(width: 1).ignoresSafeArea()
                    pane
                        .frame(width: Wide.details)
                        .environment(\.closePane) { detailsAsk.showPane(false) }
                }
                .transition(.move(edge: .trailing))
            }
        }
        // Behind the palette nothing moves for its keyboard or takes a tap.
        .ignoresSafeArea(showsPalette ? .keyboard : [])
        .allowsHitTesting(!showsPalette)
        .accessibilityHidden(showsPalette)
        .overlay {
            ZStack {
                if showsPalette {
                    SearchPalette(roster: roster, query: $searchedFor, offer: offer, finish: found)
                        // Afresh each time, even with the last one still fading out.
                        .id(searchOpens)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: showsPalette)
        }
        .background(theme.canvas.ignoresSafeArea())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background { if showsPalette { paletteKeys } else if sheet == nil { keys } }
        .environment(detailsAsk)
        // A bot's name in a chat leads to that bot's chat on this stack, so the chat on
        // screen is always the path's last and is the one counted as looked at. From a
        // regular chat it goes to Bots, where every bot's chat is.
        .environment(\.openBot) { id in
            if roster.appMode != .bots {
                // Turned to first: the mode's change counts the bot selected as looked at.
                roster.selectedID = id
                roster.appMode = .bots
                go(.bot(id))
            } else if isWide {
                go(.bot(id))
            } else if path.last != .bot(id) {
                path.append(.bot(id))
            }
        }
        .environment(\.openChat) { id in
            roster.chatSelection = .chat(id)
            roster.appMode = .chats
            go(.chat(id))
        }
    }

    /// The sheets, dialogs and alerts of the lists.
    private func asking(_ content: some View) -> some View {
        content
        .sheet(item: $presented) { which in
            switch which {
            case .settings: SettingsScreen(roster: roster)
            case .savedShares: SavedShares(roster: roster)
            case .catchUp: CatchUpScreen(roster: roster) { route in
                Telemetry.shared.record(.catchUpActed)
                openFromSheet(route)
            }
            case .spaces: SpacesSheet(roster: roster, open: openFromSheet)
                .presentationSizing(SpacesSize(width: width))
                .id(roster.loadCount)
                .onAppear { Telemetry.shared.record(.spacesOpened(source: .sidebar)) }
                .onDisappear { Telemetry.shared.record(.spacesClosed) }
            case .spaceDetail:
                if let selectedSpace {
                    SpaceDetail(roster: roster, panel: selectedSpace, open: openFromSheet).id(roster.loadCount)
                }
            case .newSpace: NewSpace(roster: roster, open: openFromSheet).id(roster.loadCount)
            case .newBot: NewBotScreen(roster: roster) { id in
                roster.selectedID = id
                roster.appMode = .bots
                go(.bot(id))
            }.id(roster.loadCount)
            case .newGroup: NewGroupScreen(roster: roster) { id in
                roster.appMode = .bots
                go(.group(id))
            }
            case .search: SearchScreen(roster: roster, query: $searchedFor, finish: found)
            }
        }
        .confirmsDelete($deletingChat, title: { "Delete “\(roster.rowTitle(for: $0))”?" }, message: "This conversation is removed from the gateway. This can't be undone.") { chat in
            Task { if let why = await roster.deleteRegularChat(chat) { problem = ("Couldn't delete chat", why) } }
        }
        .confirmsDelete(
            $deleting, title: { "Delete \($0.title)?" },
            message: "The bot, its chat, its memory and its routines are removed from the gateway. This can't be undone."
        ) { bot in
            Task { if let why = await roster.delete(bot) { problem = ("Couldn't delete \(bot.title)", why) } }
        }
        .confirmsDelete(
            $deletingGroup, title: { "Delete “\(ShownText.visible($0.name, oneLine: true))”?" },
            message: "The group and everything said in it are removed from the gateway. Its bots are kept. This can't be undone."
        ) { group in
            Task { if let why = await roster.delete(group) { problem = ("Couldn't delete \(ShownText.visible(group.name, oneLine: true))", why) } }
        }
        .alert(problem?.what ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem?.why ?? "")
        }
        .asksToRestartForNotifications(on: roster, push: push, asks: pushAsks, tells: pushTells)
        // A picture or video a chat holds, full screen over everything, in either layout.
        .background(FilePreviewPresenter(previewing: Binding(get: { detailsAsk.previewing }, set: { detailsAsk.previewing = $0 })))
    }

    /// What is on screen, the roster's selection and what counts as looked at, kept in step.
    private func kept(inStep content: some View) -> some View {
        listed(content)
        .onChange(of: path) {
            // Back at the roster nothing covers a chat, and an ask that found no chat is over.
            if path.isEmpty { detailsAsk.reset() }
            // A preview is of the chat it was opened from, as a notification tapped turns away.
            detailsAsk.previewing = nil
            detailsAsk.turned(to: pathKey)
            // A new chat has no details, and begins with none.
            if showingTarget?.isDraft == true { detailsAsk.paneOpen = false }
            prune()
            looked()
        }
        .onChange(of: ShareBridge.shared.arrival) {
            guard !isCovered, scenePhase == .active, notifications.tapped == nil,
                  notifications.pendingDecision == nil, ShareBridge.shared.request == nil,
                  !ShareBridge.shared.pending.isEmpty else { return }
            sheet = .savedShares
        }
        .onChange(of: scenePhase) { looked() }
        .onChange(of: appearsActive) { looked() }
        .onChange(of: detailsAsk.isShowing) { looked() }
        .onChange(of: isCovered) { looked() }
        .onChange(of: isPassing) { looked() }
        // Folded or unfolded with search open, it moves to the other kind. One swiped away
        // is closed; one gone for the palette is not.
        .onChange(of: showsPalette ? nil : sheet) { _, now in presented = now }
        .onChange(of: presented) { if presented == nil, !showsPalette { sheet = nil } }
        .onChange(of: showsPalette) { Wide.paletteIsOpen = showsPalette }
        .onChange(of: sheet == .search) {
            guard sheet != .search else { return }
            typedIn = nil
            roster.searchRegularChats("")
        }
        // The gateway's search of what was said, a moment after typing stops.
        .onChange(of: searchedFor) { roster.searchRegularChats(searchedFor) }
        .onAppear {
            if path.isEmpty { showSelected() }
            looked()
        }
        // Taken away (the provider step in its place): no chat of it is in front any more.
        .onDisappear {
            roster.isLookedAt = false
            Wide.paletteIsOpen = false
            notifications.showing = nil
            detailsAsk.previewing = nil
        }
    }

    private func listed(_ content: some View) -> some View {
        content
        // A notification tapped opens its chat, once the lists that hold it have come
        // (`prune`) and nothing is over them.
        .onChange(of: notifications.tapped, initial: true) {
            openTapped()
            looked()
        }
        .onChange(of: holdsTapped) { openTapped() }
        .onChange(of: listsRead) { openTapped() }
        // A new chat that its first message has made is one a notification can name.
        .onChange(of: chatOnScreen) { looked() }
        // A bot that went (deleted elsewhere) takes its chat off the screen, and so does a
        // chat archived or deleted, here or elsewhere.
        .onChange(of: roster.bots.map(\.id)) { prune() }
        .onChange(of: roster.listedGroupIDs) { prune() }
        .onChange(of: roster.regularChats.map(\.id)) { prune() }
        .onChange(of: roster.chatSelection) { follow() }
        // The lists change mode under a chat only by a way into the other mode's chat,
        // which sets the path itself; the pill shows only on the lists.
        .onChange(of: roster.appMode) {
            if roster.appMode == .chats { modeTurn.showsSpaces = false }
            modeChanged()
        }
        .onChange(of: notifications.catchUpRequested != nil && roster.phase == .loaded && !roster.setupCoversWindow && !isCovered, initial: true) { _, ready in
            guard ready, let start = notifications.catchUpRequested else { return }
            notifications.catchUpRequested = nil
            guard ContinuousClock.now < start + .seconds(45), notifications.tapped == nil,
                  ShareBridge.shared.request == nil, VoiceShortcut.shared.id == nil else { return }
            modeTurn.select(.bots, on: roster)
            Telemetry.shared.record(.catchUpOpened(source: .deepLink))
            sheet = .catchUp
        }
        // A refused delete turns to the group again.
        .onChange(of: routeIsDeleting) { looked() }
        // A group shown from elsewhere (one just made) is the one on screen; one put away
        // gives way to the bot beside the sidebar.
        .onChange(of: roster.showingGroup?.id, initial: true) {
            if let id = roster.showingGroup?.id {
                go(.group(id))
            } else if isWide, roster.appMode == .bots, !routeIsDeleting, case .group = path.last {
                showSelected()
            }
        }
        // Beside the sidebar the roster's bot is the one showing, however it was turned to:
        // a key, a notice, or the one before it deleted.
        .onChange(of: roster.selectedID) {
            if isWide, roster.appMode == .bots, roster.showingGroup == nil { showSelected() }
        }
        .onChange(of: roster.phase == .loaded) { if path.isEmpty { showSelected() } }
        .onChange(of: isWide) {
            modeTurn.showsSpaces = false
            if path.isEmpty { showSelected() }
            looked()
        }
    }

    /// The lists and what they lead to. In the wide layout the lists are in the sidebar, and
    /// the stack is always at a chat.
    private func stack(_ theme: Theme) -> some View {
        NavigationStack(path: $path) {
            root(theme)
                .background(theme.canvas.ignoresSafeArea())
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: Route.self) { route in
                    destination(route)
                        .background(BackSwipe())
                        .ignoresSafeArea(showsPalette ? .keyboard : [])
                        // Nothing to swipe back to beside the sidebar.
                        .navigationBarBackButtonHidden(isWide)
                }
        }
    }

    @ViewBuilder
    private func root(_ theme: Theme) -> some View {
        if isWide {
            ChatBar(back: {}) { Color.clear.frame(width: 1, height: 44) } trailing: { EmptyView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            lists(theme)
                .overlay(alignment: .bottom) {
                    if roster.phase == .loaded {
                        ModePill(roster: roster, turn: modeTurn, hasChats: showsChats || roster.appMode == .chats)
                            .padding(.bottom, 8)
                    }
                }
        }
    }

    @ViewBuilder
    private func lists(_ theme: Theme) -> some View {
        if roster.phase == .loaded {
            ModePager(roster: roster, turn: modeTurn, hasChats: showsChats, isOnScreen: path.isEmpty) {
                SpacesFeed(roster: roster, active: modeTurn.selected(roster) == .spaces && path.isEmpty && !isCovered,
                           create: { sheet = .newSpace }, open: openFromSheet)
                    .id(roster.loadCount)
            } bots: {
                list(theme)
            } chats: {
                ChatsList(
                    roster: roster,
                    open: { (chat: RegularChat) in go(.chat(chat.id)) },
                    details: { (chat: RegularChat, rename: Bool) in showDetails(of: chat, rename: rename) },
                    delete: { deletingChat = $0 },
                    branched: branched,
                    report: { problem = ($0, $1) })
            }
            .overlay(alignment: .top) { bar(theme) }
        } else {
            list(theme)
        }
    }

    /// A screen of its own for each chat: one taking another's place on the stack (a bot
    /// picked beside the sidebar, a notification tapped) is otherwise given the screen it
    /// replaces, with all that kept of the chat left, its NEW line among it.
    private func destination(_ route: Route) -> some View {
        screen(route).id(route)
    }

    @ViewBuilder
    private func screen(_ route: Route) -> some View {
        switch route {
        case .bot(let id):
            if let bot = roster.bots.first(where: { $0.id == id }) {
                ChatScreen(roster: roster, target: ChatTarget(bot))
            }
        case .group(let id):
            if let group = roster.listedGroup(id) {
                GroupScreen(roster: roster, group: group)
            }
        case .chat(let id):
            if let chat = roster.regularChats.first(where: { $0.id == id }) {
                ChatScreen(roster: roster, target: ChatTarget(chat))
            }
        case .draft(let id):
            if let model = drafts.models[id] {
                DraftChatScreen(roster: roster, model: model)
            }
        }
    }

    // MARK: The wide layout

    private var sidebar: Wide.Sidebar {
        Wide.sidebar(chosen: chosenSidebar, in: width, showsDetails: showsPane, hasRail: roster.appMode == .bots)
    }

    /// The sidebar as the person left it. A roster that could not be read is shown open: what
    /// went wrong and Try Again need its room.
    private var chosenSidebar: Wide.Sidebar {
        if case .failed = roster.phase { return .open }
        if roster.appMode == .chats { return hidesChats ? .hidden : .open }
        return compactsBots ? .rail : .open
    }

    private var wideSidebar: some View {
        WideSidebar(
            roster: roster, isRail: sidebar == .rail, showsChats: showsChats,
            open: open, toggleRail: expand, settings: { sheet = .settings }, search: search,
            savedShares: { sheet = .savedShares },
            catchUp: {
                Telemetry.shared.record(.catchUpOpened(source: .banner))
                sheet = .catchUp
            },
            spaces: { sheet = .spaces },
            newBot: { sheet = .newBot }, newGroup: { sheet = .newGroup }, newChat: newChat,
            botMenu: menu(for:), groupMenu: menu(for:), chatMenu: menu(for:))
    }

    private var hiddenSidebar: HiddenSidebar {
        let offersChat = roster.appMode == .chats && roster.regularChatsPhase != .unsupported
        return HiddenSidebar(
            hasNews: roster.botsNeedAttention || roster.chatsNeedAttention, show: { expand() },
            newChat: offersChat ? { newChat() } : nil)
    }

    /// The sidebar whole again: as the person left it when the pane alone took its room.
    private func expand() {
        Wide.slide(0.2) {
            if roster.appMode == .bots { compactsBots = false } else { hidesChats = false }
            if sidebar != .open { detailsAsk.paneOpen = false }
        }
    }

    private func toggleSidebar() {
        guard sidebar == .open else { return expand() }
        Wide.slide(0.2) {
            if roster.appMode == .bots { compactsBots = true } else { hidesChats = true }
        }
    }

    /// Details are beside the chat. A new chat not yet made has none.
    private var showsPane: Bool {
        guard isWide, detailsAsk.paneOpen else { return false }
        if case .draft = path.last, showing == .draft { return false }
        return !path.isEmpty
    }

    @ViewBuilder
    private var pane: some View {
        switch path.last {
        case .bot(let id):
            if let bot = roster.bots.first(where: { $0.id == id }) {
                let ask = detailsAsk.pane(for: id)
                BotDetailsScreen(bot: bot, roster: roster, startsRenaming: ask.rename, startsPickingModel: ask.picking)
                    .id(ask.id)
            }
        case .group(let id):
            if let group = roster.listedGroup(id) {
                let ask = detailsAsk.pane(for: GroupNamePill.key(id))
                GroupDetailsScreen(group: group, roster: roster, startsRenaming: ask.rename) { go(.bot($0)) }
                    .id(ask.id)
            }
        case .chat, .draft:
            if case .chat(let id) = showing, let chat = roster.regularChats.first(where: { $0.id == id }) {
                let ask = detailsAsk.pane(for: ChatTarget(chat).id)
                ChatDetailsScreen(chat: chat, roster: roster, startsRenaming: ask.rename, startsPickingModel: ask.picking)
                    .id(ask.id)
            }
        case nil:
            EmptyView()
        }
    }

    /// To a chat, by itself on the stack. Beside the sidebar it takes the place of the one
    /// there; on a phone it slides in.
    private func go(_ route: Route) {
        guard path != [route] else { return }
        guard isWide else {
            // A row of the page less in sight can be tapped as the two are turned.
            switch route {
            case .bot(let id) where roster.appMode != .bots:
                roster.selectedID = id
                roster.appMode = .bots
            case .bot, .group: roster.appMode = .bots
            case .chat, .draft: roster.appMode = .chats
            }
            path = [route]
            return
        }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { path = [route] }
    }

    private func openFromSheet(_ route: Route) {
        sheet = nil
        modeTurn.select(.bots, on: roster)
        open(route)
    }

    /// From the sidebar.
    private func open(_ route: Route) {
        // A new chat that has become this one stays on the screen it was started on.
        if case .chat(let id) = route, showing == .chat(id) { return }
        // The group already there is turned to again, and a mark on it looked past.
        if case .group = route, path == [route] { return roster.groupBackInSight() }
        go(route)
    }

    /// Puts the roster's selection beside the sidebar.
    private func showSelected() {
        guard isWide, roster.phase == .loaded else { return }
        switch roster.appMode {
        case .bots:
            if let group = roster.showingGroup {
                go(.group(group.id))
            } else if let bot = roster.bots.first(where: { $0.id == roster.selectedID }) ?? roster.mainBot {
                if path.last != .bot(bot.id) { go(.bot(bot.id)) }
            }
        case .chats:
            switch roster.chatSelection {
            case .chat(let id):
                if showing != .chat(id), roster.regularChats.contains(where: { $0.id == id }) { go(.chat(id)) }
            case .draft:
                if showing != .draft { newChat() }
            case nil:
                // The chats are still being read.
                break
            }
        }
    }

    /// The Mac's shortcuts, for a hardware keyboard.
    private var keys: some View {
        Group {
            key("Settings", ",") { sheet = .settings }
            Group {
                key("Search", "k", action: search)
                key("Search", "f", [.command, .shift], action: search)
                key("New Bot", "n", roster.appMode == .bots ? .command : [.command, .shift]) { if !roster.cannotMakeBots { sheet = .newBot } }
                key("New Chat", "n", roster.appMode == .chats ? .command : [.command, .shift]) { if roster.regularChatsPhase != .unsupported { newChat() } }
                // Not on a phone with details over the chat.
                if let target = showingTarget, isWide || !detailsAsk.isShowing {
                    if !target.isDraft { key("Find in Chat", "f") { roster.chat(for: target).find() } }
                    key("Message", "i") { roster.chat(for: target).focus() }
                }
                if isWide {
                    if showsChats { key(roster.appMode == .bots ? "Chats" : "Bots", .tab, .control) { roster.toggleAppMode() } }
                    key("Sidebar", "b", action: toggleSidebar)
                    key("Details", "i", [.command, .shift]) { if hasDetails { detailsAsk.showPane(!detailsAsk.paneOpen) } }
                    key("Back", "[") { roster.goBackInCurrentMode() }
                    key("Forward", "]") { roster.goForwardInCurrentMode() }
                    ForEach(1..<10) { place in
                        key("Go to \(place)", KeyEquivalent(Character("\(place)"))) { go(toPlace: place) }
                    }
                }
            }
            .disabled(roster.phase != .loaded)
        }
        .disabled(covered)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    /// What closes the palette. Not the palette's own: it fades out with them, and they would
    /// take the next press.
    private var paletteKeys: some View {
        Group {
            Button("Close") { found(nil) }.keyboardShortcut(.cancelAction)
            Button("Close") { found(nil) }.keyboardShortcut("k")
            Button("Close") { found(nil) }.keyboardShortcut("f", modifiers: [.command, .shift])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    /// A shortcut, which does nothing under a sheet, an alert or anything else presented over
    /// the window.
    private func key(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command, action: @escaping () -> Void) -> some View {
        Button(title) { if !Wide.isPresentedOver { action() } }.keyboardShortcut(key, modifiers: modifiers)
    }

    /// The bots and after them the groups, or the chats, as the sidebar lists them.
    private func go(toPlace place: Int) {
        switch roster.appMode {
        case .bots:
            if let id = BotOrder.bot(at: place, in: roster.order) {
                open(.bot(id))
            } else if place > roster.order.count, let group = roster.groups.dropFirst(place - 1 - roster.order.count).first {
                open(.group(group.id))
            }
        case .chats:
            if let id = BotOrder.bot(at: place, in: roster.regularOrder) { open(.chat(id)) }
        }
    }

    /// What details of the chat on screen are asked for by.
    private var pathKey: String? {
        if case .group(let id) = path.last { return GroupNamePill.key(id) }
        return showingTarget?.id
    }

    private var hasDetails: Bool { pathKey != nil && showingTarget?.isDraft != true }

    /// The bot's or regular chat on screen, or the new chat.
    private var showingTarget: ChatTarget? {
        switch path.last {
        case .bot(let id): roster.bots.first { $0.id == id }.map(ChatTarget.init)
        case .chat, .draft:
            if case .chat(let id) = showing { roster.regularChats.first { $0.id == id }.map(ChatTarget.init) } else { .draft() }
        case .group, nil: nil
        }
    }

    // MARK: Menus

    private func menu(for bot: Bot) -> BotRowMenu {
        BotRowMenu(bot: bot, roster: roster, details: { showDetails(of: $0, rename: $1) }, delete: { deleting = $0 }, report: { problem = ($0, $1) })
    }

    private func menu(for group: GroupChat) -> GroupRowMenu {
        GroupRowMenu(group: group, roster: roster, details: { showDetails(of: $0, rename: $1) }, delete: { deletingGroup = $0 })
    }

    private func menu(for chat: RegularChat) -> ChatRowMenu {
        ChatRowMenu(
            chat: chat, roster: roster, details: { showDetails(of: $0, rename: $1) }, delete: { deletingChat = $0 },
            branched: branched, report: { problem = ($0, $1) })
    }

    /// The chat a branch made, which the roster has turned to.
    private func branched() {
        if let id = roster.chatSelection?.sessionID { go(.chat(id)) }
    }

    /// A group shown from Chats goes on screen before anything is looked at, so the mode
    /// change does not put it away first.
    private func modeChanged() {
        if isWide {
            // Not where the stack is already in this mode: the way here set it.
            switch (roster.appMode, path.last) {
            case (.bots, .bot), (.bots, .group), (.chats, .chat), (.chats, .draft): break
            default: showSelected()
            }
            looked()
        } else if let id = roster.showingGroup?.id, path.last != .group(id) {
            path = [.group(id)]
        } else {
            looked()
        }
    }

    private var showsChats: Bool {
        switch roster.regularChatsPhase {
        case .loaded, .failed: true
        case .idle, .loading, .unsupported: false
        }
    }

    /// Whether the bots have been read, and the chats.
    private var listsRead: [Bool] { [roster.phase == .loaded, roster.regularChatsPhase == .loaded] }

    /// Takes off the stack every chat no longer there to show.
    /// One being archived or deleted stays until the gateway has answered, so a refusal is
    /// said on its screen.
    private func prune() {
        let bots = Set(roster.bots.map(\.id))
        let groups = Set(roster.listedGroupIDs)
        let chats = Set(roster.regularChats.map(\.id))
        // A new chat first: the one it became, once it is listed, is noted before the list
        // is looked at, so the chat being made is not taken for one gone.
        for (id, model) in drafts.models where drafts.became[id] == nil {
            if let chat = roster.regularChat(holding: model) { drafts.became[id] = chat.id }
        }
        path.removeAll { route in
            switch route {
            case .bot(let id): !bots.contains(id)
            case .group(let id): !groups.contains(id)
            case .chat(let id): !chats.contains(id)
            case .draft(let id): drafts.became[id].map { !chats.contains($0) } ?? false
            }
        }
        let open = Set(path.compactMap { if case .draft(let id) = $0 { id } else { nil } })
        drafts.models = drafts.models.filter { open.contains($0.key) }
        drafts.became = drafts.became.filter { open.contains($0.key) }
        openTapped()
        if path.isEmpty { showSelected() }
    }

    /// A new chat, blank until its first message makes it on the gateway. One left with
    /// words in it opens again as it was left.
    private func newChat() {
        roster.appMode = .chats
        if isWide, showing == .draft {
            roster.chat(for: .draft()).focus()
            return
        }
        let id = UUID()
        drafts.models[id] = roster.chat(for: .draft())
        go(.draft(id))
    }

    private func search() {
        searchedFor = ""
        roster.searchRegularChats("")
        typedIn = UIResponder.beingTypedIn
        searchOpens += 1
        sheet = .search
    }

    /// What can be done from search over the chat showing.
    private var offer: Palette.Offer {
        Palette.Offer(
            canMakeBots: !roster.cannotMakeBots && roster.phase == .loaded, hasBot: hasDetails && roster.appMode == .bots,
            canRename: !roster.cannotEditBots, showsDetails: showsPane, mode: roster.appMode,
            hasRegularChat: hasDetails && roster.appMode == .chats, canMutateChat: !roster.regularState.cannotMutate,
            canUseChats: roster.phase == .loaded && roster.regularChatsPhase != .unsupported,
            showsGroup: roster.showingGroup != nil)
    }

    /// Closes search and does what was chosen there.
    private func found(_ item: PaletteItem?) {
        guard sheet == .search else { return }
        let typedIn = typedIn
        UIResponder.beingTypedIn?.resignFirstResponder()
        switch item {
        case .bot(let id):
            sheet = nil
            roster.selectedID = id
            roster.appMode = .bots
            go(.bot(id))
        case .group(let id):
            sheet = nil
            roster.appMode = .bots
            go(.group(id))
        case .chat(let id):
            sheet = nil
            // One the list's reading does not reach is put in it from what search said.
            roster.openSearchHit(id)
            if roster.regularChats.contains(where: { $0.id == id }) { go(.chat(id)) }
        case .newChat:
            sheet = nil
            newChat()
        case .switchMode(let mode):
            sheet = nil
            // On a phone, to its list: a chat search was opened over is of the mode left.
            if !isWide { path = [] }
            roster.appMode = mode
            // Now, not as the mode is seen to have changed: search closing is seen first, and
            // what is looked at would go by the other mode's chat.
            showSelected()
        case .newBot: sheet = .newBot
        case .settings: sheet = .settings
        case .details:
            sheet = nil
            detailsAsk.showPane(!detailsAsk.paneOpen)
        case .rename:
            sheet = nil
            renameShowing()
        case nil:
            sheet = nil
            typedIn?.becomeFirstResponder()
        }
    }

    /// Details beside the chat showing, the caret in its name.
    private func renameShowing() {
        if case .bot(let id) = path.last, let bot = roster.bots.first(where: { $0.id == id }) {
            showDetails(of: bot, rename: true)
        } else if case .group(let id) = path.last, let group = roster.listedGroup(id) {
            showDetails(of: group, rename: true)
        } else if case .chat(let id) = showing, let chat = roster.regularChats.first(where: { $0.id == id }) {
            showDetails(of: chat, rename: true)
        }
    }

    /// Opens the chat of the notification tapped. Until the chat is there to open it waits:
    /// the app may only just have been started. So does one tapped over a bot or a group being
    /// made, as on the Mac.
    private func openTapped() {
        guard let target = notifications.tapped, roster.phase == .loaded, !holdsTapped else { return }
        // A preview is put away for the chat tapped, even the one under it.
        detailsAsk.previewing = nil
        let route: Route
        switch target {
        case .bot(let id):
            guard roster.bots.contains(where: { $0.id == id }) else { return waitForTapped() }
            // Turned to first: the mode's change counts the bot selected as looked at.
            roster.selectedID = id
            roster.appMode = .bots
            route = .bot(id)
        case .group(let id):
            guard let group = roster.listedGroup(id), !roster.isDeleting(group) else { return waitForTapped() }
            // Shows Bots as well, without looking at the bot last turned to there.
            roster.show(group)
            route = .group(id)
        case .chat:
            guard let chat = roster.regularChats.first(where: { target.isChat($0.id, root: $0.lineageRootID) }) else {
                return lookForTapped()
            }
            roster.chatSelection = .chat(chat.id)
            roster.appMode = .chats
            route = .chat(chat.id)
        }
        notifications.tapped = nil
        if showsPalette { UIResponder.beingTypedIn?.resignFirstResponder() }
        sheet = nil
        deleting = nil
        deletingChat = nil
        deletingGroup = nil
        problem = nil
        if isWide {
            // Details beside the chat stay, unless a sheet or an alert of theirs is over it.
            if detailsAsk.hasSheet { detailsAsk.paneOpen = false }
            open(route)
        } else if path == [route], detailsAsk.isShowing {
            // Its details are over it.
            detailsAsk.close()
        } else if path != [route] {
            detailsAsk.reset()
            path = [route]
        }
    }

    /// A chat tapped that is not there may not have been heard of yet, or may be gone: it is
    /// waited for a little, and then let go of, so that nothing opens by itself much later.
    private func waitForTapped() {
        guard let target = notifications.tapped, waitingFor != target else { return }
        waitingFor = target
        Task {
            try? await Task.sleep(for: .seconds(30))
            if notifications.tapped == target {
                notifications.tapped = nil
                notifications.pendingDecision = nil
            }
            if waitingFor == target { waitingFor = nil }
        }
    }

    /// Asks the gateway for a chat tapped that the list does not reach: one with many newer.
    private func lookForTapped() {
        guard roster.regularChatsPhase == .loaded, case .chat(let session, _)? = notifications.tapped else { return waitForTapped() }
        guard lookingFor == nil else { return }
        let target = notifications.tapped
        lookingFor = target
        Task {
            var chat: RegularChat?
            var isKnown = true
            do { chat = try await roster.regularChat(bringingIn: session) } catch { isKnown = false }
            lookingFor = nil
            // Another was tapped meanwhile.
            guard notifications.tapped == target else { return openTapped() }
            // Where the gateway could not be asked, it waits for the list to be read again.
            guard isKnown else { return waitForTapped() }
            // It may have gone on in another session, or be gone.
            if chat == nil { notifications.pendingDecision = nil }
            notifications.tapped = chat.map { .chat($0.id, root: session) }
        }
    }

    /// Opens a bot's chat with its details over it, the caret in its name if asked.
    private func showDetails(of bot: Bot, rename: Bool = false) {
        detailsAsk.ask(bot.id, rename: rename)
        go(.bot(bot.id))
    }

    /// The same for a regular chat, the caret in its title.
    private func showDetails(of chat: RegularChat, rename: Bool) {
        detailsAsk.ask(ChatTarget(chat).id, rename: rename)
        open(.chat(chat.id))
    }

    /// The same for a group.
    private func showDetails(of group: GroupChat, rename: Bool) {
        detailsAsk.ask(GroupNamePill.key(group.id), rename: rename)
        go(.group(group.id))
    }

    /// The regular chat on screen, or the new chat not yet made: once its first message has
    /// made it, the chat it became.
    private var showing: ChatSelection? {
        switch path.last {
        case .chat(let id): .chat(id)
        case .draft(let id):
            (drafts.became[id] ?? drafts.models[id].flatMap { roster.regularChat(holding: $0)?.id }).map { .chat($0) } ?? .draft
        case .bot, .group, nil: nil
        }
    }

    /// A command in the chat on screen (`/new`, `/branch`) turns the roster to another chat,
    /// and the stack goes there. Not when the chat on screen is being archived or deleted, or
    /// is gone: its screen goes back to the list instead.
    private func follow() {
        // The chats have been read, with nothing beside the sidebar yet.
        if isWide, path.isEmpty { return showSelected() }
        guard roster.appMode == .chats, let showing, let wanted = roster.chatSelection, wanted != showing else { return }
        if case .chat(let id) = showing,
           roster.regularState.deletingIDs.contains(id) || !roster.regularChats.contains(where: { $0.id == id }) {
            return
        }
        switch wanted {
        case .draft: newChat()
        case .chat(let id): if roster.regularChats.contains(where: { $0.id == id }) { go(.chat(id)) }
        }
    }

    /// A chat is looked at only while it is the one on screen and the app is in front:
    /// on the list, nothing is. The chat on screen is the roster's selection in its mode.
    /// The group or regular chat on screen is being deleted, or the chat archived: nothing in
    /// front is read until the gateway answers.
    private var routeIsDeleting: Bool {
        if case .chat(let id) = showing { return roster.regularState.deletingIDs.contains(id) }
        guard case .group(let id) = path.last, let group = roster.listedGroup(id) else { return false }
        return roster.isDeleting(group)
    }

    /// Something of ours is over the chat: the cover, a sheet or an alert of the lists'
    /// (search among them), one of its details', what it is attaching from (the camera,
    /// Photos, Files), a picture or video of its open in Quick Look, what a command of its
    /// asks first, or what notifications ask or tell.
    /// Nothing under it is looked at.
    private var isCovered: Bool { isCoveredOtherwise || pushAsks || pushTells }

    /// The same, less what notifications ask or tell, which come only when nothing else is over
    /// the lists or a chat.
    private var isCoveredOtherwise: Bool {
        covered || sheet != nil || deleting != nil || deletingChat != nil || deletingGroup != nil || problem != nil
            || detailsAsk.hasSheet || detailsAsk.voiceGuideOpen || detailsAsk.isAttaching
            || detailsAsk.goalOpen
            || detailsAsk.previewing != nil || showingChat?.confirming != nil
    }

    /// Whether to restart Hermes for an update of the notifications plugin is asked, once.
    /// Never over Settings, which offers it already.
    private var pushAsks: Bool {
        guard let push, roster.phase == .loaded, !push.isInSettings, !isCoveredOtherwise else { return false }
        return push.asksToRestart
    }

    /// A restart asked for in that question went wrong, and is said where it was asked.
    private var pushTells: Bool {
        guard let push, roster.phase == .loaded, !push.isInSettings, !isCoveredOtherwise, !pushAsks else { return false }
        return push.restartFailed != nil
    }

    /// The chat on screen, a group's aside.
    private var showingChat: ChatModel? {
        if case .draft(let id) = path.last { return drafts.models[id] }
        return showingTarget.map(roster.chat(for:))
    }

    /// The chat beside the sidebar shows only until one tapped has come: not once the lists
    /// that would hold that one have, without it.
    private var isPassing: Bool {
        guard isWide, let tapped = notifications.tapped else { return false }
        guard tapped == waitingFor, lookingFor == nil else { return true }
        return switch tapped {
        case .bot: false
        case .group: roster.listedGroupIDs.isEmpty
        case .chat: roster.regularChatsPhase == .idle || roster.regularChatsPhase == .loading
        }
    }

    /// The chat on screen, as a notification names it.
    private var chatOnScreen: PushTarget? {
        switch path.last {
        case .bot(let id): .bot(id)
        case .group(let id): .group(id)
        case .chat, .draft:
            showing?.sessionID.map { id in .chat(id, root: roster.regularChats.first { $0.id == id }?.lineageRootID) }
        case nil: nil
        }
    }

    private func looked() {
        let lookedAt = scenePhase == .active && appearsActive && !isCovered && !isPassing && !path.isEmpty && (isWide || !detailsAsk.isShowing) && !routeIsDeleting
        // Nothing is in front any more: said before the selection moves, so a group put away
        // as the list comes back does not count the bot behind it as looked at.
        if !lookedAt { roster.isLookedAt = false }
        if case .bot(let id) = path.last {
            // Turning to a bot puts a group away.
            if roster.selectedID != id { roster.selectedID = id }
        } else if let showing, !routeIsDeleting, roster.chatSelection != showing {
            roster.chatSelection = showing
        }
        // A group is on screen only while it is the path's last: anything else puts it away.
        // Beside the sidebar, a group left for Chats is the one come back to, as on the Mac.
        // One being deleted is not turned to again, so its selection never outlives it.
        if case .group(let id) = path.last, let group = roster.listedGroup(id), !roster.isDeleting(group) {
            // Not while the stack waits for the chats to be read: that would turn back to Bots.
            if roster.appMode == .bots, roster.showingGroup?.id != id { roster.show(group) }
        } else if !isWide || roster.appMode == .bots {
            roster.leaveGroup()
        }
        // Coming to the front again counts what came meanwhile as read (`isLookedAt`'s didSet).
        roster.isLookedAt = lookedAt
        notifications.showing = lookedAt ? chatOnScreen : nil
    }

    @ViewBuilder
    private func list(_ theme: Theme) -> some View {
        switch roster.phase {
        case .loaded:
            ScrollView {
                LazyVStack(spacing: 0) {
                    SavedSharesButton { sheet = .savedShares }
                    CatchUpButton(roster: roster) {
                        Telemetry.shared.record(.catchUpOpened(source: .banner))
                        sheet = .catchUp
                    }
                    if let main = roster.mainBot { row(main, theme) }
                    if roster.otherBots.isEmpty, roster.mainBot != nil, !roster.cannotMakeBots {
                        Button { sheet = .newBot } label: {
                            HStack(spacing: 14) {
                                HStack(spacing: -7) {
                                    ForEach(BotStarter.allCases.prefix(3)) { BotAvatar($0.look, size: 26) }
                                }.accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Add a bot").font(.headline)
                                    Text("Trips, Books, Daily and more").font(.subheadline).foregroundStyle(theme.secondaryText)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(theme.secondaryText)
                            }.padding(16).background(theme.bubble, in: .rect(cornerRadius: 22))
                        }.buttonStyle(.plain).padding(.horizontal, 18).padding(.top, 14)
                    }
                    ForEach(roster.otherBots) { row($0, theme) }
                    // Group chats: a section of their own under the bots, where the gateway
                    // has them and there are bots enough to make one.
                    if roster.offersGroups, !roster.groups.isEmpty || roster.seatableBots.count >= GroupSupport.fewestMembers {
                        groupsHeading(theme)
                        ForEach(roster.groups) { groupRow($0, theme) }
                    }
                }
                .padding(.top, ListBars.gap)
                .padding(.bottom, ListBars.gap)
            }
        case .failed(let why):
            VStack(spacing: 14) {
                BotAvatar(.main, size: 56)
                Text(why)
                    .font(.system(size: 15))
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
                .frame(width: 180)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading, .needsSetup:
            BotAvatar(.main, size: 56, isWorking: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The controls floating over the list's top, Liquid Glass drawn as one set. What scrolls
    /// under them goes into the system's scroll edge effect (`underListBars`).
    private func bar(_ theme: Theme) -> some View {
        GlassEffectContainer {
        HStack {
            // The gateway's badge, as the reference's account badge: Settings.
            Button { sheet = .settings } label: {
                // The name's first letter; an address has none worth showing.
                let first = (roster.gatewayNickname ?? "").trimmingCharacters(in: .whitespaces).first
                Group {
                    if let first, first.isLetter { Text(verbatim: String(first).uppercased()) } else { Image(systemName: "server.rack") }
                }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .floating(in: Circle(), theme: theme, glass: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            Spacer()
            HStack(spacing: 10) {
                RoundButton(symbol: "magnifyingglass", label: "Search", action: search)
                // One button, so only what is in it changes as the lists turn.
                let makesChat = roster.appMode == .chats
                if modeTurn.selected(roster) == .spaces {
                    RoundButton(symbol: "plus", label: "New Space") { sheet = .newSpace }
                } else if makesChat ? roster.regularChatsPhase != .unsupported : !roster.cannotMakeBots {
                    RoundButton(symbol: makesChat ? "square.and.pencil" : "plus", label: makesChat ? "New Chat" : "New Bot") {
                        if makesChat { newChat() } else { sheet = .newBot }
                    }
                }
            }
        }
        }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .clearOfWindowButtons()
        .padding(.top, 6)
        .padding(.bottom, 14)
        .barBackdrop(.top)
    }

    private func row(_ bot: Bot, _ theme: Theme) -> some View {
        let preview = roster.rowPreview(for: bot)
        return Button {
            go(.bot(bot.id))
        } label: {
            HStack(spacing: 14) {
                BotAvatar(roster.look(for: bot), size: 52, work: roster.work(of: bot))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: bot.title)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let last = bot.chat?.lastActive {
                            Text(RowTime.text(last))
                                .font(.system(size: 14))
                                .foregroundStyle(theme.secondaryText.opacity(0.8))
                        }
                    }
                    HStack(spacing: 8) {
                        Text(verbatim: preview.isEmpty ? " " : preview)
                            .font(.system(size: 15))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if roster.showsDot(for: bot) {
                            Circle().fill(theme.unread).frame(width: 9, height: 9)
                                .accessibilityLabel("Unread")
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListRowStyle())
        .contextMenu { menu(for: bot) }
    }

    private func groupsHeading(_ theme: Theme) -> some View {
        HStack {
            Text("Group Chats")
                .font(.system(size: 14))
                .foregroundStyle(theme.secondaryText)
            Spacer()
            Button { sheet = .newGroup } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(roster.seatableBots.count < GroupSupport.fewestMembers)
            .opacity(roster.seatableBots.count < GroupSupport.fewestMembers ? 0.4 : 1)
            .accessibilityLabel("New Group Chat")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.top, 14)
    }

    private func groupRow(_ group: GroupChat, _ theme: Theme) -> some View {
        let name = ShownText.visible(group.name, oneLine: true)
        let preview = roster.rowPreview(for: group)
        let looks = group.members.compactMap { roster.look(ofMember: $0.id, in: group) }
        return Button {
            go(.group(group.id))
        } label: {
            HStack(spacing: 14) {
                // The faces gathered where a bot's face is, so groups line up with the bots.
                GroupCluster(looks: looks, ground: theme.canvas, side: 54)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: name)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let last = group.updatedAt {
                            Text(RowTime.text(last))
                                .font(.system(size: 14))
                                .foregroundStyle(theme.secondaryText.opacity(0.8))
                        }
                    }
                    HStack(spacing: 8) {
                        Text(verbatim: preview.isEmpty ? " " : preview)
                            .font(.system(size: 15))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if roster.showsDot(for: group) {
                            Circle().fill(theme.unread).frame(width: 9, height: 9)
                                .accessibilityLabel(roster.isWaiting(group) ? "Waiting for you" : "Unread")
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListRowStyle())
        .accessibilityLabel(roster.showsDot(for: group)
            ? "\(name), group chat, \(roster.isWaiting(group) ? "waiting for you" : "unread")"
            : "\(name), group chat")
        .contextMenu { menu(for: group) }
    }
}
