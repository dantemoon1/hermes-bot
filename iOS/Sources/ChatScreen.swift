import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// A chat, a bot's one chat or a regular one: its messages, with Back and its name
/// floating over the top and the message box at the foot.
struct ChatScreen: View {
    let roster: RosterModel
    let target: ChatTarget
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    /// The person's bubble takes the bot's colour, unless turned off in Settings.
    @AppStorage(SentBubble.colorKey) private var takesBotColor = true
    @State private var position = ScrollPosition(edge: .bottom)
    /// The message a long press was made on, while the sheet of its actions is up.
    @State private var held: HeldMessage?
    /// The first row said since the chat was last read, which the NEW line goes above.
    @State private var new = ChatNewLine()
    /// Another bot's chat, gone to from its name, where nothing above holds the way there.
    @State private var goingTo: Bot.ID?
    @Environment(\.openBot) private var openBot
    @Environment(\.isWide) private var isWide
    /// Finding words in what the chat has on screen: the bar in the message box's place.
    @State private var isFinding = false
    @State private var findQuery = ""
    @State private var currentFind: ChatFind.Match?
    /// Each step brings its find into sight, even the one already gone to.
    @State private var findJumps = 0
    /// Where the fade under the bot's name ends and the message box begins, in
    /// `InlinePage.pane`: a page may send only while its line is between the two.
    @State private var barBottom: CGFloat?
    @State private var boxTop: CGFloat?
    @State private var menuTop: CGFloat?

    init(roster: RosterModel, target: ChatTarget) {
        self.roster = roster
        self.target = target
    }

    /// The colour of the person's bubble. A regular chat has no bot of its own to take it from.
    private var bubble: AvatarColor {
        SentBubble.color(for: target.bot.map { roster.look(for: $0) }, takesBotColor: takesBotColor)
    }

    /// How near the top of what is shown the chat is scrolled.
    private enum Top { case far, near, fits }

    /// Where the chat is scrolled: how far from its end, to keep it there as it grows, and
    /// how near its top, to read older messages in.
    private struct Place: Equatable {
        var height: CGFloat
        var room: CGFloat
        var fromEnd: CGFloat
        var offset: CGFloat
        var top: Top
        var width: CGFloat
        var inset: CGFloat
    }

    /// Where the chat was last scrolled, and whether older rows are on their way. Not state:
    /// it changes with every step of a scroll, and nothing is drawn from it.
    private final class ScrollMemo {
        var last: Place?
        /// Older rows are on their way (`ChatModel.olderShown` as it was when asked for): when
        /// they come, what was in sight is kept in place.
        var pagingFrom: Int?
        var reads = 0
    }
    @State private var scrollMemo = ScrollMemo()
    /// What keeps the chat where it was scrolled as its width changes.
    @State private var scrollPlace = ScrollPlace()
    @State private var top = Top.far
    /// The chat whose end has been reached since it opened (by `ChatModel.viewID`): a scroll
    /// view that has just opened can say it is at the top before it gets to its end.
    @State private var landedIn: UUID?

    var body: some View {
        let theme = Theme(scheme)
        let chat = roster.chat(for: target)
        // A regular chat has no face: its working mark is the dots alone.
        let look = target.bot.map { roster.look(for: $0) }
        let finds = isFinding ? findsIn(chat) : []
        Group {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch chat.phase {
                    case .loaded:
                        let items = chat.items
                        let lines = chat.settledQuestions
                        // Each command's note after what the chat ended with when it ran; at the
                        // end when that is no longer shown.
                        let shownIDs = Set(items.map(\.id))
                        let placed = Dictionary(grouping: chat.notes.filter { $0.after.map(shownIDs.contains) ?? false }, by: { $0.after! })
                        let gone = chat.notes.filter { $0.after.map { !shownIDs.contains($0) } ?? false }
                        ForEach(lines[nil] ?? []) { QuestionLine(asked: $0) }
                        // Made while the chat was empty: before everything said since.
                        ForEach(chat.notes.filter { $0.after == nil }) { note(chat, $0) }
                        ForEach(items) { item in
                            if item.id == new.from { NewLine(size: 11) }
                            MessageRow(item: item, look: self.look(of: item, in: chat), color: bubble, target: target, roster: roster,
                                       hold: { if !HeldOffers($0, in: chat).isEmpty { held = $0 } }, react: { chat.react($0, to: $1, of: target, through: roster) }, open: open)
                                .equatable()
                                .keepsPlace(item.id, in: scrollPlace)
                            ForEach(lines[item.id] ?? []) { QuestionLine(asked: $0) }
                            ForEach(placed[item.id] ?? []) { note(chat, $0) }
                        }
                        ForEach(gone) { note(chat, $0) }
                        ForEach(chat.questions.open) { asked in
                            QuestionCard(asked: asked, target: target, chat: chat, gatewayName: roster.gatewayName ?? "the gateway", look: look)
                                .bubbleWidth()
                        }
                        if chat.isWaitingForWords {
                            WorkingMark(look, status: chat.waitingStatus, work: chat.work)
                                .padding(.top, 4)
                        }
                        if let problem = chat.sendProblem {
                            Text(problem)
                                .font(.system(size: 14))
                                .foregroundStyle(theme.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
                        }
                    default:
                        EmptyView()
                    }
                }
                .padding(.top, ChatHeader.contentGap)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatColumn()
                .coordinateSpace(name: ScrollPlace.space)
            }
            .defaultScrollAnchor(.bottom)
            // Under its bars, top and foot, as Apple's own apps blur what scrolls under glass:
            // named, since by default the foot has none.
            .scrollEdgeEffectStyle(.soft, for: .all)
            // Not while a menu stands over the box: the foot's blur would reach up beside it
            // as far as the menu goes.
            .scrollEdgeEffectHidden(menuTop != nil, for: .bottom)
            .scrollPosition($position)
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Place.self) { geometry in
                // The container is what lies between the insets (the bar's room above, the
                // message box below), and the offset is counted from above the top inset.
                let room = geometry.containerSize.height
                let shownFrom = geometry.contentOffset.y + geometry.contentInsets.top
                return Place(
                    height: geometry.contentSize.height, room: room,
                    fromEnd: geometry.contentSize.height - shownFrom - room,
                    offset: geometry.contentOffset.y,
                    top: geometry.contentSize.height <= room ? .fits : shownFrom < 600 ? .near : .far,
                    width: geometry.containerSize.width, inset: geometry.contentInsets.top
                )
            } action: { was, now in
                scrollMemo.last = now
                scrollPlace.scrolled(shown: now.offset + now.inset, fromEnd: now.fromEnd, resized: was.width > 0 && was.width != now.width)
                // Not before its rows are shown: an empty chat is at its end, and the first
                // pass of a loaded one is at its top before it moves to the end.
                if now.fromEnd < 2, chat.phase == .loaded, !chat.items.isEmpty, landedIn != chat.viewID { landedIn = chat.viewID }
                // Wider or narrower: what was in sight is put back there.
                if scrollPlace.isMoving { return }
                // Rows read in above leave what was in sight where it was: as far from the
                // end as it was the moment before they came. Once, for those rows.
                if let from = scrollMemo.pagingFrom, chat.olderShown > from, now.height > was.height {
                    scrollMemo.pagingFrom = nil
                    position.scrollTo(y: max(0, was.offset + was.inset + now.height - was.height))
                    return
                }
                // Not while older rows are on their way: the rows coming put the chat
                // elsewhere, and saying now that it is near the top would read on at once.
                if scrollMemo.pagingFrom == nil, top != now.top { top = now.top }
                // The end stays in sight as a reply or a question arrives and as the keyboard
                // comes up, unless the person has scrolled away from it.
                // While finding, the find gone to stays in sight instead, as the keyboard
                // comes up.
                if isFinding, now.room < was.room, currentFind != nil {
                    findJumps += 1
                    return
                }
                if (was.height != now.height || was.room != now.room), was.fromEnd < 80, now.fromEnd > 1 {
                    position.scrollTo(edge: .bottom)
                }
            }
            .onScrollPhaseChange { _, phase in if phase == .interacting { scrollPlace.letGo() } }
            .onAppear {
                scrollPlace.scroll = { if let y = $0 { position.scrollTo(y: y) } else { position.scrollTo(edge: .bottom) } }
                scrollPlace.ids = { Set(chat.items.map(\.id)) }
            }
            // Near the top once it has landed on its end, or when it all fits: a page more of
            // the chat's history is read in.
            .onChange(of: chat.canLoadOlder && (top == .fits || top == .near && landedIn == chat.viewID), initial: true) { _, wants in
                guard wants else { return }
                top = .far
                scrollMemo.pagingFrom = chat.olderShown
                scrollMemo.reads += 1
                let read = scrollMemo.reads
                Task {
                    let shown = await chat.loadOlder(target, from: roster)
                    // What came is in place: where the chat now is says whether to read on.
                    // One that did not come is not asked for again until the chat is scrolled.
                    try? await Task.sleep(for: .milliseconds(400))
                    guard scrollMemo.reads == read else { return }
                    scrollMemo.pagingFrom = nil
                    if shown, let last = scrollMemo.last, top != last.top { top = last.top }
                }
            }
            // Anything else that moves the chat comes before keeping its place.
            .onChange(of: chat.scrollCount) {
                scrollMemo.pagingFrom = nil
                scrollPlace.letGo()
                position.scrollTo(edge: .bottom)
            }
            // A question the bot is waiting on is brought into sight when it comes.
            .onChange(of: chat.questions.open.map(\.id)) { before, now in
                scrollMemo.pagingFrom = nil
                guard now.contains(where: { !before.contains($0) }) else { return }
                scrollPlace.letGo()
                withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
            }
            // Older rows being read in above: just under the bot's name.
            .overlay(alignment: .top) {
                if chat.isLoadingOlder {
                    ProgressView()
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
            // The find gone to is brought into sight; one that has gone from the chat gives
            // way to the newest that is left.
            .onChange(of: finds) { _, finds in
                if let currentFind, finds.contains(currentFind) { return }
                currentFind = finds.last
                findJumps += 1
            }
            // What is typed goes to the newest find, whatever was gone to before.
            .onChange(of: findQuery) {
                currentFind = findsIn(chat).last
                findJumps += 1
            }
            // To the block the find is in, not the whole message: a long reply centred on
            // the screen can have its end under the keyboard.
            .onChange(of: findJumps) {
                guard let find = currentFind else { return }
                let id = ChatFind.partID(find.item, find.block)
                // Once the finds' marks are drawn: a scroll asked for in the same pass as the
                // rows change lands at the top.
                let jump = findJumps
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(30))
                    guard jump == findJumps, isFinding else { return }
                    scrollMemo.pagingFrom = nil
                    scrollPlace.letGo()
                    withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(id: id, anchor: .center) }
                }
            }
        }
        .environment(\.chatClear, barBottom.flatMap { bottom in boxTop.map { min($0, menuTop ?? $0) }.flatMap { bottom < $0 ? bottom...$0 : nil } })
        .overlay { state(chat, look, theme) }
        // The chat's own bars, top and foot: it begins below the one and ends above the other,
        // and scrolls under both into the system's scroll edge effect.
        .safeAreaBar(edge: .top, spacing: 0) {
            bar(look, chat, theme)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(InlinePage.pane)).maxY } action: { barBottom = $0 }
                .barBackdrop(.top)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if isFinding {
                    FindBar(
                        query: $findQuery, count: finds.count,
                        place: currentFind.flatMap { finds.firstIndex(of: $0) },
                        step: {
                            currentFind = ChatFind.step($0, from: currentFind, in: finds)
                            findJumps += 1
                        },
                        close: {
                            closeFind()
                            // Once the message box is back in the bar's place.
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(50))
                                chat.focus()
                            }
                        }
                    )
                } else if chat.phase == .loaded, !chat.cannotSend {
                    Composer(target: target, chat: chat, roster: roster) { menuTop = $0 }
                        .onDisappear { menuTop = nil }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(InlinePage.pane)).minY } action: { boxTop = $0 }
            .barBackdrop(.bottom)
        }
        .coordinateSpace(name: InlinePage.pane)
        .heldActions($held, at: \.at, between: (barBottom, boxTop), height: { HeldOffers($0, in: chat).height }) {
            MessageActionsSheet(held: $0, target: target, chat: chat, roster: roster, isPopover: isWide)
        }
        .background(theme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        // By the chat's own model, so a new chat made by its first message is not read again:
        // its screen stays as it was, the answer arriving in it.
        .task(id: chat.viewID) {
            // Opened at its latest page, however far back it was read last time.
            chat.showLatest()
            // Taken before its history is shown and counts as read.
            new.opened(target, in: chat, of: roster)
            await chat.load(target, from: roster)
            new.place(in: chat)
        }
        // The history may be read in by another reading than that one.
        .onChange(of: chat.shows) { new.place(in: chat) }
        // A slash command that waits for the person to agree. Cancel is what Return does.
        .alert(
            chat.confirming?.title ?? "",
            isPresented: Binding(get: { chat.confirming != nil }, set: { if !$0 { chat.confirming = nil } }),
            presenting: chat.confirming
        ) { asked in
            Button("Cancel", role: .cancel) { asked.cancel() }
            Button(asked.action) { asked.run() }
        } message: { asked in
            Text(asked.message)
        }
        // A bot's name in a message leads to its chat.
        .environment(\.openURL, OpenURLAction { url in
            guard let id = Mentions.bot(of: url) else { return .systemAction }
            open(id)
            return .handled
        })
        // Older messages read in may hold the first one said since it was read.
        .onChange(of: chat.items.first?.id) {
            new.olderShown(in: chat)
        }
        // A bot gone to that is deleted meanwhile goes too.
        .onChange(of: roster.bots.map(\.id)) { _, now in
            if let goingTo, !now.contains(goingTo) { self.goingTo = nil }
        }
        .navigationDestination(item: $goingTo) { id in
            if let bot = roster.bots.first(where: { $0.id == id }) {
                ChatScreen(roster: roster, target: ChatTarget(bot))
            }
        }
        // The chat in front is the one being read, also when it was gone to from a name.
        .onAppear { if let id = target.bot?.id, roster.selectedID != id { roster.selectedID = id } }
        // While questions with choices are open the message box is their typed answer.
        .onChange(of: chat.questions.clarifying?.instance, initial: true) { _, now in chat.clarifyingChanged(to: now) }
        .sensoryFeedback(.impact(weight: .medium), trigger: held) { _, now in now != nil }
        // What wants the message box takes its place back from finding: words put in it (a
        // suggestion, a command's, a send given back), questions docked on it, or a chat
        // that stops showing.
        .onChange(of: chat.focusAsks) {
            guard isFinding else { return }
            closeFind()
            // The message box was not there to hear this ask: ask again once it is back.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                chat.focus()
            }
        }
        // Asked for with a key (⌘F).
        .onChange(of: chat.findAsks) { openFind() }
        .onChange(of: chat.questions.clarifying != nil) { _, now in if now, isFinding { closeFind() } }
        .onChange(of: chat.phase) { _, now in if now != .loaded, isFinding { closeFind() } }
        .onDisappear { chat.leave() }
    }

    /// Opens the bar for finding, over a chat that is showing: one still loading has
    /// nothing to find in yet.
    private func openFind() {
        let chat = roster.chat(for: target)
        guard chat.phase == .loaded, chat.questions.clarifying == nil, !chat.items.isEmpty else { return }
        isFinding = true
    }

    /// The magnifier is there only over a chat with something to find in, and not while the
    /// bot's questions hold the message box or the bar for finding does.
    private var offersFind: Bool {
        let chat = roster.chat(for: target)
        return !target.isDraft && chat.phase == .loaded && chat.questions.clarifying == nil && !chat.items.isEmpty && !isFinding
    }

    private func closeFind() {
        isFinding = false
        findQuery = ""
        currentFind = nil
    }

    /// Every find in what the chat has on screen, from the top down, in the words as each
    /// bubble shows them.
    private func findsIn(_ chat: ChatModel) -> [ChatFind.Match] {
        ChatFind.matches(of: findQuery, in: chat.items.compactMap { item in
            ChatFind.shownBlocks(of: item, in: chat).map { (item.id, mentioned($0, in: item)) }
        })
    }

    /// A message's blocks with what is found marked, while finding.
    private func marked(_ blocks: [StyledBlock], in item: TranscriptItem) -> [StyledBlock] {
        isFinding ? ChatFind.marked(blocks, in: item.id, query: findQuery, current: currentFind, theme: Theme(scheme)) : blocks
    }

    /// Goes to another bot's chat, from its name. Not this bot's own, and not one gone.
    private func open(_ id: Bot.ID) {
        guard id != target.bot?.id, roster.bots.contains(where: { $0.id == id }) else { return }
        if let openBot { openBot(id) } else { goingTo = id }
    }

    private func note(_ chat: ChatModel, _ note: ChatNote) -> some View {
        NoteView(note: note, bot: target.speakerTitle) { chat.dismissNote(note.id) }
            .bubbleWidth()
    }

    /// A message's blocks with each handle that names a bot drawn as that bot. Only in a
    /// bot's chat, where bots can be reached by name; and not in a message still on its way,
    /// shown as typed.
    private func mentioned(_ blocks: [StyledBlock], in item: TranscriptItem) -> [StyledBlock] {
        guard case .bot = target.kind, !item.id.hasPrefix("user--"), !item.id.hasPrefix("bot--"),
              blocks.contains(where: { $0.raw.contains("@") }) else { return blocks }
        return Mentions.drawn(blocks, roster.mentionBook)
    }

    /// What a row shows, read from the chat here so the row itself reads nothing of it.
    private func look(of item: TranscriptItem, in chat: ChatModel) -> RowLook {
        var look = RowLook()
        switch item {
        case .date, .activity:
            break
        case .notice(_, let notice):
            // A message to another bot coming back: said with that bot's name and face, by the
            // bot the job's command names or the handle Hermes said it by.
            if let delivery = notice.delivery,
               let bot = roster.bots.first(where: { $0.id == delivery.profile })
                ?? roster.bots.first(where: { delivery.handle != nil && roster.handle(of: $0) == delivery.handle }) {
                look.sender = Sender(bot: bot, look: roster.look(for: bot))
            }
        case .bot(let id, let text):
            look.reactions = chat.reactions[id] ?? []
            look.canReact = chat.canReact(id)
            // A reply still arriving has an id below nothing; stored, it has its own. One
            // that arrived whole and could not be read back can change no more either.
            look.isSettled = id >= 0 || !chat.isWorking
            look.blocks = marked(mentioned(chat.styled[item.id] ?? Self.plain(text), in: item), in: item)
        case .user(let id, let text):
            look.reactions = chat.reactions[id] ?? []
            // Only a stored message is read for what went with it. One on its way is the
            // words as typed, whatever they say.
            if id >= 0 { look.parts = chat.parts(of: text) }
            if id == chat.sentAttachmentsRow { look.onItsWay = chat.sentAttachments }
            look.words = id < 0 ? text : look.parts.words
            // Bold, italics, code and links inside a line, as the Mac draws them, and a stored
            // message's handles as the bots they name.
            if let words = look.words, !words.isEmpty {
                let styled = chat.styled[item.id] ?? Self.plain(words)
                look.drawnWords = mentioned(styled, in: item).first?.text
                // What is found, marked so it reads on the bubble's own colour.
                if isFinding, let drawn = look.drawnWords {
                    let here = currentFind.flatMap { $0.item == item.id && $0.block == 0 ? $0.index : nil }
                    look.drawnWords = ChatFind.markedOnBubble(drawn, query: findQuery, current: here, bubble: bubble, theme: Theme(scheme))
                }
            }
        case .fromBot(let id, let message):
            look.reactions = chat.reactions[id] ?? []
            // Its face and name as the roster has them now.
            look.sender = message.sender(among: roster.bots).map { Sender(bot: $0, look: roster.look(for: $0)) }
            look.blocks = marked(mentioned(chat.styled[item.id] ?? Self.plain(message.words), in: item), in: item)
        }
        return look
    }

    private static func plain(_ text: String) -> [StyledBlock] {
        [StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))]
    }

    @ViewBuilder
    private func state(_ chat: ChatModel, _ look: AvatarLook?, _ theme: Theme) -> some View {
        switch chat.phase {
        case .loading:
            if let look { BotAvatar(look, size: 44, isWorking: true) } else { ProgressView() }
        case .loaded where chat.items.isEmpty && !chat.isWorking && target.isDraft:
            DraftChatStart(roster: roster)
                .padding(32)
        case .loaded where chat.items.isEmpty && !chat.isWorking:
            VStack(spacing: 12) {
                if let look { BotAvatar(look, size: 64) }
                Text(verbatim: target.displayTitle)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(theme.text)
                if let description = target.bot?.description, !description.isEmpty {
                    Text(verbatim: description)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(32)
        case .failed(let why):
            VStack(spacing: 14) {
                Text(why)
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("Try Again") { Task { await chat.load(target, from: roster) } }
                    .buttonStyle(PrimaryButtonStyle())
                    .frame(width: 180)
            }
            .padding(32)
        default:
            EmptyView()
        }
    }

    private func bar(_ look: AvatarLook?, _ chat: ChatModel, _ theme: Theme) -> some View {
        ChatBar(back: { dismiss() }) {
            // A tap on a bot's name shows its details. A new chat has only its heading, in
            // the middle of the screen.
            if !target.isDraft { BotNamePill(roster: roster, target: target, look: look, work: chat.work) }
        } trailing: {
            if offersFind { RoundButton(symbol: isWide ? "text.magnifyingglass" : "magnifyingglass", label: "Find in Chat") { openFind() } }
        }
    }
}
