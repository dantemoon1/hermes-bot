import Foundation
import HermesKit

/// What the search palette can find and do.
public enum PaletteItem: Equatable, Identifiable {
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

    public var id: String {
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

public enum Palette {
    /// A bot or regular chat as the palette knows it: title, preview, and searchable extras.
    public struct Entry: Equatable, Sendable {
        public let id: String
        public let title: String
        public let preview: String
        public var also = ""

        public init(id: String, title: String, preview: String, also: String = "") {
            self.id = id
            self.title = title
            self.preview = preview
            self.also = also
        }
    }

    /// What the window is able to do just now, which decides the actions on offer.
    public struct Offer: Equatable, Sendable {
        public var canMakeBots = true
        /// A bot is showing, so there is one to rename and to see the details of.
        public var hasBot = true
        public var canRename = true
        public var showsDetails = false
        public var mode: AppMode = .bots
        public var hasRegularChat = false
        public var canMutateChat = true
        public var canUseChats = true
        /// A group chat shows in place of the bot's, so Rename and Details are the group's.
        public var showsGroup = false

        public init(
            canMakeBots: Bool = true, hasBot: Bool = true, canRename: Bool = true, showsDetails: Bool = false,
            mode: AppMode = .bots, hasRegularChat: Bool = false, canMutateChat: Bool = true, canUseChats: Bool = true,
            showsGroup: Bool = false
        ) {
            self.canMakeBots = canMakeBots
            self.hasBot = hasBot
            self.canRename = canRename
            self.showsDetails = showsDetails
            self.mode = mode
            self.hasRegularChat = hasRegularChat
            self.canMutateChat = canMutateChat
            self.canUseChats = canUseChats
            self.showsGroup = showsGroup
        }
    }

    private static func words(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func answers(_ text: String, words: [String]) -> Bool {
        words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// The bots and the actions that answer to what was typed, bots first. Nothing typed
    /// gives everything. Capitals and accents make no difference.
    public static func items(for query: String, bots: [Entry], offer: Offer = Offer()) -> (bots: [PaletteItem], actions: [PaletteItem]) {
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

    public static let emptyChatLimit = 5
    public static let queryChatLimit = 10

    /// Unified search across bots, regular chats (local + server FTS5), and mode-aware actions.
    public static func search(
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

    public static func title(of action: PaletteItem, offer: Offer = Offer()) -> String {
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
    public static func chosen(_ id: PaletteItem.ID?, in all: [PaletteItem]) -> PaletteItem? {
        all.first { $0.id == id } ?? all.first
    }

    /// The item a step up or down from the one lit, going round at the ends.
    public static func step(_ by: Int, from id: PaletteItem.ID?, in all: [PaletteItem]) -> PaletteItem? {
        guard let lit = chosen(id, in: all), let at = all.firstIndex(of: lit) else { return nil }
        return all[(at + by + all.count) % all.count]
    }
}

extension RosterModel {
    /// What search finds here for what was typed: bots and after them group chats, regular
    /// chats (the gateway's own search of what was said among them), and the app's actions.
    public func found(for query: String, offer: Palette.Offer) -> (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem]) {
        Palette.search(
            for: query,
            bots: bots.filter { !deleting.contains($0.id) }.map {
                Palette.Entry(
                    id: $0.id, title: $0.title, preview: rowPreview(for: $0),
                    also: "\($0.name) \($0.description) \(previews[$0.id] ?? "")")
            },
            chats: regularOrder.compactMap { id in
                regularChats.first { $0.id == id }.map {
                    Palette.Entry(id: $0.id, title: rowTitle(for: $0), preview: rowPreview(for: $0))
                }
            },
            serverHits: regularChatSearchResults,
            mode: appMode,
            offer: offer,
            groups: offersGroups ? groups.map {
                Palette.Entry(id: $0.id, title: $0.name, preview: rowPreview(for: $0), also: memberNames(of: $0))
            } : [])
    }
}
