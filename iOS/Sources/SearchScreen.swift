import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Search, as the reference's: a card floating over the list, with the list's own bar in
/// sight above it. The keyboard comes up with it and the card then fills the screen; the
/// Search key puts the keyboard away and the card settles back.
/// Bots are found by name first and then by the last thing said, then group chats, found by
/// name and then by their bots' names or the last thing said, then regular chats (the newest
/// five with nothing typed, ten matches once something is, the gateway's own search of what
/// was said among them), then the app's actions that can be done just now. Each row says
/// what it is at its end, and the filter keeps to one kind.
struct SearchScreen: View {
    let roster: RosterModel
    /// What is typed, which outlasts a fold or a turn to the wide layout's palette.
    @Binding var query: String
    /// Closes search and does what was chosen, if anything was. The one way out.
    let finish: (PaletteItem?) -> Void
    @State private var filter = Kind.all
    @FocusState private var isSearching: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    /// What search can be kept to.
    private enum Kind: String, CaseIterable, Identifiable {
        case all = "All", bots = "Bots", groups = "Groups", chats = "Chats"
        var id: String { rawValue }
    }

    /// The kinds there are to keep to on this gateway.
    private var kinds: [Kind] {
        Kind.allCases.filter {
            switch $0 {
            case .all, .bots: true
            case .groups: roster.offersGroups && !roster.groups.isEmpty
            case .chats: offer.canUseChats
            }
        }
    }

    /// The one asked for, while there is any of it.
    private var kept: Kind { kinds.contains(filter) ? filter : .all }

    /// From the lists no bot or chat is showing, so there is none to rename or see the
    /// details of.
    private var offer: Palette.Offer {
        Palette.Offer(
            canMakeBots: !roster.cannotMakeBots && roster.phase == .loaded, hasBot: false,
            mode: roster.appMode, hasRegularChat: false,
            canUseChats: roster.phase == .loaded && roster.regularChatsPhase != .unsupported)
    }

    private var found: (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem]) {
        roster.found(for: query, offer: offer)
    }

    /// The rows to show, in their order.
    private var rows: [PaletteItem] {
        let found = found
        return switch kept {
        case .all: found.bots + found.chats + found.actions
        case .bots: found.bots.filter { if case .bot = $0 { true } else { false } }
        case .groups: found.bots.filter { if case .group = $0 { true } else { false } }
        case .chats: found.chats
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        let rows = rows
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { row($0, theme) }
            }
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.immediately)
        .overlay(alignment: .top) {
            if rows.isEmpty {
                Text(isWaiting ? "Searching…" : "Nothing found")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 48)
            }
        }
        // What scrolls up under the controls goes into the system's edge effect.
        .safeAreaBar(edge: .top, spacing: 0) { bar(theme).barBackdrop(.top) }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .presentationDetents([.custom(FloatingCard.self)])
        .presentationBackground(theme.control)
        .onAppear { isSearching = true }
    }

    /// Chats may still be on their way to the list.
    private var isWaiting: Bool { roster.isSearchingRegularChats && (kept == .all || kept == .chats) }

    /// Close, the words and the filter.
    private func bar(_ theme: Theme) -> some View {
        GlassEffectContainer { HStack(spacing: 8) {
            Button { finish(nil) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17.6, weight: .medium))
                    .frame(width: 44, height: 44)
                    .floating(in: Circle(), theme: theme, glass: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                TextField("Search", text: $query)
                    .font(.body)
                    .focused($isSearching)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityLabel("Search")
                if isWaiting {
                    ProgressView().controlSize(.small)
                }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, query.isEmpty ? 14 : 5)
            .frame(minHeight: 44)
            // The words are typed on it, so it does not answer a touch as a button does.
            .floating(in: Capsule(), theme: theme, glass: true, interactive: false)
            if kinds.count > 2 { filterButton(theme) }
        } }
        .padding(.horizontal, 17)
        .padding(.top, 17)
        .padding(.bottom, 12)
        // The words share the bar with two buttons, so they stop growing before the rows do.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    /// Keeps to one kind. Filled while it does.
    private func filterButton(_ theme: Theme) -> some View {
        let isOn = kept != .all
        return Menu {
            Picker("Show", selection: Binding { kept } set: { filter = $0 }) {
                ForEach(kinds) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .modifier(FilterLook(isOn: isOn, theme: theme))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter")
        .accessibilityValue(kept.rawValue)
    }

    /// The filter on glass while it keeps to nothing, and filled in ink while it does.
    private struct FilterLook: ViewModifier {
        let isOn: Bool
        let theme: Theme
        func body(content: Content) -> some View {
            if isOn {
                content.foregroundStyle(theme.canvas).background(Circle().fill(theme.text)).contentShape(Circle())
            } else {
                content.floating(in: Circle(), theme: theme, glass: true)
            }
        }
    }

    private func row(_ item: PaletteItem, _ theme: Theme) -> some View {
        Button { finish(item) } label: {
            HStack(spacing: 15) {
                SearchFace(item: item, roster: roster, side: 44, ground: theme.control)
                words(of: item, theme)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListRowStyle())
    }

    @ViewBuilder
    private func words(of item: PaletteItem, _ theme: Theme) -> some View {
        if let line = SearchLine(item, roster: roster, query: query, offer: offer) {
            lines(line.title, line.preview, kind: line.kind, dot: line.dot, theme)
        }
    }

    /// A row's name and line, with what it is at the end of the name, and the dot, where it
    /// has one, under that. At the largest sizes of type what it is goes under the line.
    private func lines(_ title: String, _ preview: String, kind: String?, dot: String?, _ theme: Theme) -> some View {
        let isLarge = typeSize.isAccessibilitySize
        let kind = kept == .all ? kind : nil
        let preview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(isLarge ? 2 : 1)
                Spacer(minLength: 8)
                if let kind, !isLarge { self.kind(kind, theme) }
            }
            if !preview.isEmpty || dot != nil {
                HStack(spacing: 8) {
                    Text(marked(preview))
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(isLarge ? 2 : 1)
                    Spacer(minLength: 8)
                    if let dot { self.dot(dot, theme) }
                }
            }
            if let kind, isLarge { self.kind(kind, theme) }
        }
    }

    private func kind(_ text: String, _ theme: Theme) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(theme.secondaryText.opacity(0.8))
            .fixedSize()
    }

    private func dot(_ label: String, _ theme: Theme) -> some View {
        Circle().fill(theme.unread).frame(width: 9, height: 9)
            .accessibilityLabel(label)
    }

    /// A row's line with the words typed in it heavier.
    private func marked(_ line: String) -> AttributedString {
        var marked = AttributedString(line)
        for word in query.split(whereSeparator: \.isWhitespace) {
            for found in ChatFind.ranges(of: String(word), in: marked) {
                marked[found].font = .subheadline.weight(.semibold)
            }
        }
        return marked
    }
}

/// As tall as leaves the list's own bar in sight above, so the card floats clear of the
/// screen's edges. With the keyboard up the system takes it to the top.
private struct FloatingCard: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        context.maxDetentValue - 42
    }
}

/// What a row of search says: its name, the line under it, what it is, and what its dot
/// means where it has one. Nil for something that has gone.
struct SearchLine {
    let title: String
    var preview = ""
    var kind: String?
    var dot: String?

    @MainActor
    init?(_ item: PaletteItem, roster: RosterModel, query: String, offer: Palette.Offer) {
        switch item {
        case .bot(let id):
            guard let bot = roster.bots.first(where: { $0.id == id }) else { return nil }
            (title, preview, kind) = (bot.title, roster.rowPreview(for: bot), "Bot")
            dot = roster.showsDot(for: bot) ? (roster.isWaiting(bot) ? "Waiting for you" : "Unread") : nil
        case .group(let id):
            guard let group = roster.groups.first(where: { $0.id == id }) else { return nil }
            (title, preview, kind) = (ShownText.visible(group.name, oneLine: true), roster.rowPreview(for: group), "Group")
            dot = roster.showsDot(for: group) ? (roster.isWaiting(group) ? "Waiting for you" : "Unread") : nil
        case .chat(let id):
            let local = roster.regularChats.first { $0.id == id }
            let remote = roster.regularChatSearchResults.first { $0.id == id }
            title = local.map(roster.rowTitle(for:)) ?? remote?.title ?? "Chat"
            kind = "Chat"
            // What the gateway found while something is typed; the chat's own line otherwise.
            let typed = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let preview = (typed ? remote?.snippet : nil) ?? local.map(roster.rowPreview(for:)) ?? remote?.snippet ?? ""
            self.preview = RosterModel.hidesDuplicatePreview(title: title, preview: preview) ? "" : preview
            dot = local.flatMap { roster.showsDot(for: $0) ? (roster.isWaiting(for: $0) ? "Waiting for you" : "Unread") : nil }
        default:
            title = Palette.title(of: item, offer: offer)
        }
    }
}

/// The face at the start of a row of search, or an action's symbol in a circle.
struct SearchFace: View {
    let item: PaletteItem
    let roster: RosterModel
    let side: CGFloat
    /// What is behind it.
    let ground: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            switch item {
            case .bot(let id):
                if let bot = roster.bots.first(where: { $0.id == id }) {
                    BotAvatar(roster.look(for: bot), size: side)
                }
            case .group(let id):
                if let group = roster.groups.first(where: { $0.id == id }) {
                    GroupCluster(looks: group.members.compactMap { roster.look(ofMember: $0.id, in: group) }, ground: ground, side: side + 2)
                }
            default:
                Group {
                    if item == .switchMode(.bots) {
                        BotsModeGlyph(size: side / 2, lineWidth: side * 0.036)
                    } else {
                        Image(systemName: symbol)
                    }
                }
                .font(.system(size: side * 0.386))
                .foregroundStyle(theme.secondaryText)
                .frame(width: side, height: side)
                // An edge and no fill, as the Mac's.
                .overlay(Circle().strokeBorder(theme.hairline))
            }
        }
        .frame(width: side, height: side)
    }

    private var symbol: String {
        switch item {
        case .chat: "bubble.left"
        case .newBot: "plus"
        case .newChat: "square.and.pencil"
        case .rename: "pencil"
        case .details: "sidebar.right"
        case .switchMode: "bubble.left.and.bubble.right"
        case .settings: "gearshape"
        case .bot, .group: ""
        }
    }
}
