import HermesBotUI
import HermesKit
import SwiftUI

/// What the search palette can find and do.
enum PaletteItem: Equatable, Identifiable {
    case bot(Bot.ID)
    case chat(String)
    /// A group chat, listed with the bots.
    case group(String)
    case newBot
    case newChat
    case rename
    case details
    case switchMode(AppMode)
    case settings

    var id: String {
        switch self {
        case .bot(let id): "bot-\(id)"
        case .chat(let id): "chat-\(id)"
        case .group(let id): "group-\(id)"
        case .newBot: "new-bot"
        case .newChat: "new-chat"
        case .rename: "rename"
        case .details: "details"
        case .switchMode(let mode): "mode-\(mode.rawValue)"
        case .settings: "settings"
        }
    }
}

enum Palette {
    /// A bot or regular chat as the palette knows it: title, preview, and searchable extras.
    struct Entry: Equatable {
        let id: String
        let title: String
        let preview: String
        var also = ""
    }

    /// What the window is able to do just now, which decides the actions on offer.
    struct Offer: Equatable {
        var canMakeBots = true
        /// A bot is showing, so there is one to rename and to see the details of.
        var hasBot = true
        var canRename = true
        var showsDetails = false
        var mode: AppMode = .bots
        var hasRegularChat = false
        var canMutateChat = true
        var canUseChats = true
        /// A group chat shows in place of the bot's, so Rename and Details are the group's.
        var showsGroup = false
    }

    private static func words(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func answers(_ text: String, words: [String]) -> Bool {
        words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// The bots and the actions that answer to what was typed, bots first. Nothing typed
    /// gives everything. Capitals and accents make no difference.
    static func items(for query: String, bots: [Entry], offer: Offer = Offer()) -> (bots: [PaletteItem], actions: [PaletteItem]) {
        let words = words(in: query)
        // A bot whose name answers comes before one found by anything else about it.
        let named = bots.filter { answers($0.title, words: words) }
        let otherwise = bots.filter { !answers($0.title, words: words) && !words.isEmpty && answers("\($0.title) \($0.also) \($0.preview)", words: words) }
        var actions: [PaletteItem] = []
        if offer.canMakeBots { actions.append(.newBot) }
        if offer.hasBot, offer.canRename { actions.append(.rename) }
        if offer.hasBot { actions.append(.details) }
        actions.append(.settings)
        return ((named + otherwise).map { .bot($0.id) }, actions.filter { answers(title(of: $0, offer: offer), words: words) })
    }

    static let emptyChatLimit = 5
    static let queryChatLimit = 10

    /// Unified search across bots, regular chats (local + server FTS5), and mode-aware actions.
    static func search(
        for query: String,
        bots: [Entry],
        chats: [Entry],
        serverHits: [ChatSearchResult],
        mode: AppMode,
        offer: Offer,
        groups: [Entry] = []
    ) -> (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem]) {
        let words = words(in: query)
        // Group chats come after the bots they are made of, found by name and then by their
        // bots' names or the last thing said.
        let namedGroups = groups.filter { answers($0.title, words: words) }
        let otherGroups = groups.filter { !answers($0.title, words: words) && !words.isEmpty && answers("\($0.also) \($0.preview)", words: words) }
        let namedBots = bots.filter { answers($0.title, words: words) }
        let otherBots = bots.filter { !answers($0.title, words: words) && !words.isEmpty && answers("\($0.title) \($0.also) \($0.preview)", words: words) }

        let namedChats = chats.filter { answers($0.title, words: words) }
        let otherChats = chats.filter { !answers($0.title, words: words) && !words.isEmpty && answers("\($0.title) \($0.also) \($0.preview)", words: words) }
        let localMatched = (namedChats + otherChats).map(\.id)
        let localSet = Set(localMatched)
        let remoteMatched = words.isEmpty ? [] : serverHits.map(\.id).filter { !localSet.contains($0) }
        let shownChats = words.isEmpty
            ? Array(localMatched.prefix(emptyChatLimit))
            : Array((localMatched + remoteMatched).prefix(queryChatLimit))

        var actions: [PaletteItem] = []
        switch mode {
        case .chats:
            if offer.canUseChats { actions.append(.newChat) }
            if offer.hasRegularChat, offer.canMutateChat { actions.append(.rename) }
            if offer.hasRegularChat { actions.append(.details) }
            if offer.canMakeBots { actions.append(.newBot) }
            actions.append(.switchMode(.bots))
            actions.append(.settings)
        case .bots:
            if offer.canMakeBots { actions.append(.newBot) }
            if offer.hasBot, offer.canRename { actions.append(.rename) }
            if offer.hasBot { actions.append(.details) }
            if offer.canUseChats {
                actions.append(.newChat)
                actions.append(.switchMode(.chats))
            }
            actions.append(.settings)
        }

        return (
            (namedBots + otherBots).map { .bot($0.id) } + (namedGroups + otherGroups).map { .group($0.id) },
            shownChats.map { .chat($0) },
            actions.filter { answers(title(of: $0, offer: offer), words: words) }
        )
    }

    static func title(of action: PaletteItem, offer: Offer = Offer()) -> String {
        switch action {
        case .newBot: return "New Bot"
        case .newChat: return "New Chat"
        case .rename: return offer.mode == .chats ? "Rename Chat" : offer.showsGroup ? "Rename Group" : "Rename Bot"
        case .details:
            let what = offer.mode == .chats ? "Chat" : offer.showsGroup ? "Group" : "Bot"
            return offer.showsDetails ? "Hide \(what) Details" : "\(what) Details"
        case .switchMode(let targetMode):
            return targetMode == .chats ? "Switch to Chats" : "Switch to Bots"
        case .settings: return "Settings"
        case .bot, .chat, .group: return ""
        }
    }

    /// The item to light and to do on Return: the one chosen if it is still on offer,
    /// otherwise the first. Chosen by what it is and not by its place, so the list changing
    /// under an open palette never moves the choice to something else.
    static func chosen(_ id: PaletteItem.ID?, in all: [PaletteItem]) -> PaletteItem? {
        all.first { $0.id == id } ?? all.first
    }

    /// The item a step up or down from the one lit, going round at the ends.
    static func step(_ by: Int, from id: PaletteItem.ID?, in all: [PaletteItem]) -> PaletteItem? {
        guard let lit = chosen(id, in: all), let at = all.firstIndex(of: lit) else { return nil }
        return all[(at + by + all.count) % all.count]
    }
}

/// The search palette: bots, regular chats (local and server FTS5), and the app's actions.
struct SearchView: View {
    let roster: RosterModel
    let showsDetails: Bool
    /// Closes the palette and does what was chosen, if anything was. The one way out.
    let finish: (PaletteItem?) -> Void
    @State private var query = ""
    @State private var chosenID: PaletteItem.ID?
    @FocusState private var isSearching: Bool
    @Environment(\.colorScheme) private var scheme

    private var offer: Palette.Offer {
        Palette.Offer(
            canMakeBots: !roster.cannotMakeBots && roster.phase == .loaded,
            hasBot: roster.selected != nil,
            canRename: !roster.cannotEditBots,
            showsDetails: showsDetails,
            mode: roster.appMode,
            hasRegularChat: roster.selectedRegularChat != nil,
            canMutateChat: !roster.regularState.cannotMutate,
            canUseChats: roster.phase == .loaded && roster.regularChatsPhase != .unsupported,
            showsGroup: roster.showingGroup != nil
        )
    }

    private var found: (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem]) {
        Palette.search(
            for: query,
            bots: roster.bots.filter { !roster.deleting.contains($0.id) }.map {
                Palette.Entry(
                    id: $0.id, title: $0.title, preview: roster.rowPreview(for: $0),
                    also: "\($0.name) \($0.description) \(roster.previews[$0.id] ?? "")"
                )
            },
            chats: roster.regularOrder.compactMap { id in
                roster.regularChats.first { $0.id == id }.map {
                    Palette.Entry(id: $0.id, title: roster.rowTitle(for: $0), preview: roster.rowPreview(for: $0))
                }
            },
            serverHits: roster.regularChatSearchResults,
            mode: roster.appMode,
            offer: offer,
            groups: roster.groups.map {
                Palette.Entry(id: $0.id, title: $0.name, preview: roster.rowPreview(for: $0), also: roster.memberNames(of: $0))
            }
        )
    }

    private func ordered(_ found: (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem])) -> [PaletteItem] {
        found.bots + found.chats + found.actions
    }

    var body: some View {
        let theme = Theme(scheme)
        let found = found
        let all = ordered(found)
        let chosen = Palette.chosen(chosenID, in: all)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                TextField("Search Bots, Chats, Settings…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 18))
                    .foregroundStyle(theme.text)
                    .focused($isSearching)
                    .onSubmit { if let chosen { finish(chosen) } }
                    .onKeyPress(.downArrow) { move(1, in: all) }
                    .onKeyPress(.upArrow) { move(-1, in: all) }
                    .accessibilityLabel("Search")
                if roster.isSearchingRegularChats {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 58)

            if all.isEmpty {
                Text(roster.isSearchingRegularChats ? "Searching…" : "Nothing found")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        results(found, chosen, theme)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(Self.listHeight(for: found), 480))
                    .onChange(of: chosen) {
                        if let chosen { scroller.scrollTo(chosen.id) }
                    }
                }
            }
        }
        .frame(width: 560)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        // One shadow, under the palette as a whole, not one under every row inside it.
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
        // Near the top of the window, where the reference puts it, not the middle.
        .padding(.top, 120)
        .padding(.bottom, 24)
        .frame(maxHeight: .infinity, alignment: .top)
        // Escape closes it wherever the caret is, as it does the other panels.
        .background {
            Button("Close") { finish(nil) }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        // What is lit is held by name from the start, not only once a key or the pointer has
        // chosen: otherwise a bot arriving above it would take the light, and Return with it.
        .onAppear {
            roster.searchRegularChats("")
            chosenID = all.first?.id
        }
        .onDisappear {
            roster.searchRegularChats("")
        }
        .onChange(of: query) { _, now in
            roster.searchRegularChats(now)
            chosenID = ordered(self.found).first?.id
        }
        .onChange(of: all.map(\.id)) { _, ids in
            if !ids.contains(where: { $0 == chosenID }) { chosenID = ids.first }
        }
        .task {
            // After the panel is on screen; sooner and the field does not take the caret.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            isSearching = true
        }
    }

    private func move(_ step: Int, in all: [PaletteItem]) -> KeyPress.Result {
        chosenID = Palette.step(step, from: chosenID, in: all)?.id
        return .handled
    }

    private func results(_ found: (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem]), _ chosen: PaletteItem?, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !found.bots.isEmpty {
                heading("Bots", theme)
                ForEach(found.bots) { row($0, isChosen: $0 == chosen, theme) }
            }
            if !found.chats.isEmpty {
                heading("Chats", theme)
                    .padding(.top, found.bots.isEmpty ? 0 : 10)
                ForEach(found.chats) { row($0, isChosen: $0 == chosen, theme) }
            }
            if !found.actions.isEmpty {
                heading("Actions", theme)
                    .padding(.top, found.bots.isEmpty && found.chats.isEmpty ? 0 : 10)
                ForEach(found.actions) { row($0, isChosen: $0 == chosen, theme) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private func heading(_ title: String, _ theme: Theme) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .frame(height: 15, alignment: .leading)
            .padding(.leading, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }

    private static func listHeight(for found: (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem])) -> CGFloat {
        let counts = [found.bots.count, found.chats.count, found.actions.count].filter { $0 > 0 }
        guard !counts.isEmpty else { return 0 }
        let rows = CGFloat(counts.reduce(0, +)) * 52
        let headings = CGFloat(counts.count) * 31
        let sectionGaps = CGFloat(max(0, counts.count - 1)) * 10
        return rows + headings + sectionGaps + 8
    }

    @ViewBuilder
    private func row(_ item: PaletteItem, isChosen: Bool, _ theme: Theme) -> some View {
        Button { finish(item) } label: {
            HStack(spacing: 12) {
                switch item {
                case .bot(let id):
                    if let bot = roster.bots.first(where: { $0.id == id }) {
                        BotAvatar(roster.look(for: bot), size: 28, isWorking: roster.isWorking(bot))
                            .frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bot.title)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(theme.text)
                            let preview = roster.rowPreview(for: bot)
                            if !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .lineLimit(1)
                    }
                case .group(let id):
                    if let group = roster.groups.first(where: { $0.id == id }) {
                        GroupCluster(
                            looks: group.members.compactMap { roster.bot(in: $0) }.map { roster.look(for: $0) },
                            ground: isChosen ? theme.chosen : theme.control, side: 30
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: ShownText.visible(group.name, oneLine: true))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(theme.text)
                            let preview = roster.rowPreview(for: group)
                            if !preview.isEmpty {
                                Text(verbatim: preview)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .lineLimit(1)
                    }
                case .chat(let id):
                    let local = roster.regularChats.first(where: { $0.id == id })
                    let remote = roster.regularChatSearchResults.first(where: { $0.id == id })
                    let title = local.map(roster.rowTitle(for:)) ?? remote?.title ?? "Chat"
                    let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let preview = (hasQuery ? remote?.snippet : nil)
                        ?? local.map(roster.rowPreview(for:))
                        ?? remote?.snippet
                        ?? ""
                    let showPreview = !RosterModel.hidesDuplicatePreview(title: title, preview: preview)
                    Image(systemName: "bubble.left")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 30, height: 30)
                        .overlay(Circle().strokeBorder(theme.hairline))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.text)
                        if showPreview {
                            Text(preview)
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    .lineLimit(1)
                default:
                    Group {
                        if item == .switchMode(.bots) {
                            BotsModeGlyph(size: 14.5, lineWidth: 1.55)
                        } else {
                            Image(systemName: symbol(of: item))
                                .font(.system(size: 13))
                        }
                    }
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 30, height: 30)
                    // An edge and no fill, so it shows on the card and on the lit row alike.
                    .overlay(Circle().strokeBorder(theme.hairline))
                    Text(Palette.title(of: item, offer: offer))
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                }
                Spacer(minLength: 8)
                if case .bot(let id) = item, let bot = roster.bots.first(where: { $0.id == id }), roster.showsDot(for: bot) {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(roster.isWaiting(bot) ? "Waiting for you" : "Unread")
                } else if case .group(let id) = item, let group = roster.groups.first(where: { $0.id == id }), roster.showsDot(for: group) {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(roster.isWaiting(group) ? "Waiting for you" : "Unread")
                } else if case .chat(let id) = item, let chat = roster.regularChats.first(where: { $0.id == id }), roster.showsDot(for: chat) {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(roster.waitingText(for: ChatTarget(chat)) != nil ? "Waiting for you" : "Unread")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(theme.chosen.opacity(isChosen ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        // The caret stays in the field, so typing and the arrow keys always work.
        .focusable(false)
        // The pointer chooses as the arrow keys do, so there is only ever one lit row.
        .onHover { if $0 { chosenID = item.id } }
        .id(item.id)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func symbol(of item: PaletteItem) -> String {
        switch item {
        case .newBot: "plus"
        case .newChat: "square.and.pencil"
        case .rename: "pencil"
        case .details: "sidebar.right"
        case .switchMode(let targetMode):
            targetMode == .chats ? "bubble.left.and.bubble.right" : ""
        case .settings: "gearshape"
        case .bot, .chat, .group: ""
        }
    }
}
