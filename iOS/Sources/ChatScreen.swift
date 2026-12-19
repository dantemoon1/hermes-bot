import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

private struct ChatBrowserWatchBinding: ViewModifier {
    let chat: ChatModel
    let target: ChatTarget
    let roster: RosterModel
    @Environment(\.scenePhase) private var scenePhase

    private struct Key: Equatable {
        let viewID: UUID
        let load: Int
        let generation: Int
        let session: String?
        let working: Bool
        let usingBrowser: Bool
        let usingWebBrowser: Bool
    }

    func body(content: Content) -> some View {
        let key = Key(
            viewID: chat.viewID,
            load: roster.loadCount,
            generation: roster.connectionGeneration,
            session: chat.browserWatchSessionID,
            working: chat.isWorking,
            usingBrowser: chat.isUsingBrowser,
            usingWebBrowser: chat.isUsingWebBrowser
        )
        content
            .task(id: key) {
                if chat.isUsingWebBrowser || chat.browserWatch.isVisibleInChat || chat.usedBrowserInSession {
                    chat.noteBrowserUse()
                    roster.checkBrowserSetupIfNeeded()
                }
                await chat.browserWatch.observe(chat: chat, target: target, roster: roster)
            }
            .onChange(of: chat.browserWatch.isVisibleInChat) { _, visible in
                if visible {
                    chat.noteBrowserUse()
                    roster.checkBrowserSetupIfNeeded()
                }
            }
            .onAppear {
                chat.browserWatch.setSceneActive(scenePhase == .active)
            }
            .onDisappear {
                if chat.browserWatch.mode != .fullScreen {
                    chat.browserWatch.setSceneActive(false)
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                chat.browserWatch.setSceneActive(phase == .active)
            }
    }
}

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
    @State private var phoneDestination: PhoneDestination?
    @State private var showsBrowserSetup = false
    @State private var browserSetupModel: BrowserSettingsModel?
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
    #if DEBUG && targetEnvironment(simulator)
    @State private var flightPosition = FlightPlacement()

    private func flightViewer(_ viewer: WatchFixture, chat: ChatModel, origin: String?) -> some View {
        BrowserSample(fixture: viewer, theme: Theme(scheme), working: chat.isWorking,
                      updatedAbove: flightPosition.updatedAbove) { stage, revision, fits in
            guard let origin, !chat.isWorking else { return }
            var placement = flightPosition
            placement.receive(stage, revision: revision, origin: origin, fits: fits,
                              stillPresent: chat.transcript.contains { $0.id == flightPosition.anchor })
            if flightPosition != placement { flightPosition = placement }
        }
        .bubbleWidth().id(viewer.url)
    }
    #endif
    @State private var routineChanges = RoutineChanges()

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
        /// Frame (in `ScrollPlace.space`) of the newest assistant message, so replies taller
        /// than the viewport stop at their top instead of chasing the bottom edge.
        var latestBot: (id: TranscriptItem.ID, minY: CGFloat, height: CGFloat)?
        /// Set when a new assistant reply grows the scroll view before its row geometry arrives,
        /// so the row's own callback can still pin it to the top if it is taller than the viewport.
        var pendingPinBotID: TranscriptItem.ID?
    }
    @State private var scrollMemo = ScrollMemo()
    /// What keeps the chat where it was scrolled as its width changes.
    @State private var scrollPlace = ScrollPlace()
    @State private var top = Top.far
    /// The chat whose end has been reached since it opened (by `ChatModel.viewID`): a scroll
    /// view that has just opened can say it is at the top before it gets to its end.
    @State private var landedIn: UUID?
    @State private var isScrolledUp = false

    var body: some View {
        let theme = Theme(scheme)
        let chat = roster.chat(for: target)
        let decision = PhoneNotifications.shared.pendingDecision
        let destination = decision?.chatRow(in: chat, target: target)
        let look = target.bot.map { roster.look(for: $0) }
        let finds = isFinding ? findsIn(chat) : []
        Group {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch chat.phase {
                    case .loaded:
                        let items = chat.transcript
                        #if DEBUG && targetEnvironment(simulator)
                        let viewer = WatchFixture(roster: roster, target: target)
                        let origin = viewer?.flightAgent == true ? WatchFixture.flightAnchor(in: items) : nil
                        let flightAnchor = origin == nil ? nil : flightPosition.anchor.flatMap { anchor in
                            items.contains { $0.id == anchor } ? anchor : nil
                        } ?? origin
                        #endif
                        let lines = chat.settledQuestions
                        // Each command's note after what the chat ended with when it ran; at the
                        // end when that is no longer shown.
                        let shownIDs = Set(items.map(\.id))
                        let placed = Dictionary(grouping: chat.notes.filter { $0.after.map(shownIDs.contains) ?? false }, by: { $0.after! })
                        let gone = chat.notes.filter { $0.after.map { !shownIDs.contains($0) } ?? false }
                        ForEach(lines[nil] ?? []) { QuestionLine(asked: $0).id("decision-\($0.id)") }
                        // Made while the chat was empty: before everything said since.
                        ForEach(chat.notes.filter { $0.after == nil }) { note(chat, $0) }
                        let lastBotID = items.last(where: { if case .bot = $0 { return true }; return false })?.id
                        ForEach(items) { item in
                            if item.id == new.from { NewLine(size: 11) }
                            MessageRow(item: item, look: self.look(of: item, in: chat), color: bubble, target: target, roster: roster,
                                       hold: { if !HeldOffers($0, in: chat).isEmpty { held = $0 } }, react: { chat.react($0, to: $1, of: target, through: roster) }, open: open)
                                .equatable()
                                .keepsPlace(item.id, in: scrollPlace)
                                .background {
                                    if item.id == lastBotID {
                                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ScrollPlace.space)) } action: { frame in
                                            scrollMemo.latestBot = (item.id, frame.minY, frame.height)
                                            if scrollMemo.pendingPinBotID == item.id {
                                                scrollMemo.pendingPinBotID = nil
                                                if let room = scrollMemo.last?.room, frame.height > room - 24 {
                                                    position.scrollTo(y: max(0, frame.minY - 16))
                                                }
                                            }
                                        }
                                    }
                                }
                            #if DEBUG && targetEnvironment(simulator)
                            if item.id == flightAnchor, let viewer {
                                flightViewer(viewer, chat: chat, origin: origin)
                            } else if viewer?.flightAgent == true, flightPosition.updatedAbove,
                                      item.id == flightPosition.selectedAt {
                                Label("Updated above", systemImage: "airplane")
                                    .font(.footnote).foregroundStyle(theme.secondaryText)
                                    .padding(.leading, 14)
                            }
                            if case .bot(2, _) = item, let fixture = SignInFixture(roster: roster, target: target) {
                                SignInSample(fixture: fixture, theme: theme).id(fixture.url)
                            }
                            if let connections = roster.deviceConnections, connections.isSample, let session = target.bot?.chat?.liveID,
                               case .user(let row, _) = item {
                                DeviceReceipt(connections: connections, session: session, row: row, theme: theme)
                            }
                            #endif
                            ForEach(lines[item.id] ?? []) { QuestionLine(asked: $0).id("decision-\($0.id)") }
                            ForEach(placed[item.id] ?? []) { note(chat, $0) }
                        }
                        ForEach(gone) { note(chat, $0) }
                        if let bot = target.bot {
                            GoalRow(bot: bot, roster: roster, chat: chat).id(chat.viewID)
                        }
                        ForEach(chat.questions.open) { asked in
                            QuestionCard(asked: asked, target: target, chat: chat, gatewayName: roster.gatewayName ?? "the gateway", look: look)
                                .bubbleWidth()
                                .id("decision-\(asked.id)")
                        }
                        #if DEBUG && targetEnvironment(simulator)
                        if flightAnchor == nil, let fixture = viewer {
                            flightViewer(fixture, chat: chat, origin: origin)
                        }
                        if let turn = chat.deviceTurn, turn.waiting, let bot = target.bot {
                            DeviceQuestion(turn: turn, bot: bot.title, theme: theme).id(turn.id)
                        }
                        #endif
                        if let phoneBrowserSummary = PhoneBrowserEngine.shared.summary(
                            forScope: roster.deviceConnections?.scopeKey,
                            profile: target.profile,
                            sessionID: chat.browserWatchSessionID
                        ) {
                            PhoneBrowserPill(summary: phoneBrowserSummary, theme: theme)
                                .bubbleWidth()
                        }
                        if chat.browserWatch.isVisibleInChat || chat.browserWatch.mode == .fullScreen {
                            BrowserWatchView(
                                snapshot: chat.browserWatch.snapshot,
                                actions: chat.browserWatch.viewActions,
                                activity: chat.browserWatchActivity
                            )
                            .bubbleWidth()
                        }
                        if chat.usedBrowserInSession, let browserPrompt = roster.browserPromptModel {
                            browserSetupCard(browserPrompt, theme: theme)
                                .bubbleWidth()
                        }
                        if let progress = chat.progress, !chat.absorbsLiveBrowserNarration {
                            WorkingMark(progress)
                                .id(progress.began)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let bot = target.bot, chat.unsentSpace != nil {
                            SpaceRecovery(roster: roster, bot: bot, chat: chat)
                        } else if let problem = chat.sendProblem {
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
                followBottomIfNeeded(was: was, now: now, in: chat)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting {
                    scrollPlace.letGo()
                    scrollMemo.pendingPinBotID = nil
                }
            }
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
                scrollMemo.pendingPinBotID = nil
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
            .revealPendingCard(target: target, chat: chat, roster: roster)
            .revealDecision(destination) { row in
                if isFinding { closeFind() }
                scrollMemo.pagingFrom = nil
                scrollPlace.letGo()
                position.scrollTo(id: row, anchor: .center)
            }
            .overlay(alignment: .bottomTrailing) {
                if isScrolledUp, !isFinding, chat.phase == .loaded {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .floating(in: Circle(), theme: theme, glass: true)
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
                    .accessibilityLabel("Scroll to latest")
                    .padding(.trailing, 12)
                    .padding(.bottom, 8)
                }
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
        .environment(\.chatClear, barBottom.flatMap { bottom in boxTop.flatMap { bottom < $0 ? bottom...$0 : nil } })
        .overlay { state(chat, look, theme) }
        // The chat's own bars, top and foot: it begins below the one and ends above the other,
        // and scrolls under both into the system's scroll edge effect.
        .safeAreaBar(edge: .top, spacing: 0) {
            bar(look, chat, theme)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(InlinePage.pane)).maxY } action: { barBottom = $0 }
                .background {
                    if !isWide {
                        // Keep scrolled text clear of the name below the avatar.
                        // The native scroll edge ends at the toolbar buttons.
                        VStack(spacing: 0) {
                            theme.canvas
                            LinearGradient(colors: [theme.canvas, theme.canvas.opacity(0)],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: ChatHeader.contentGap)
                        }
                        .padding(.bottom, -ChatHeader.contentGap)
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                    }
                }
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
                    Composer(target: target, chat: chat, roster: roster)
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
            scrollMemo.latestBot = nil
            scrollMemo.pendingPinBotID = nil
            isScrolledUp = false
            // Opened at its latest page, however far back it was read last time.
            chat.showLatest()
            // Taken before its history is shown and counts as read.
            new.opened(target, in: chat, of: roster)
            await chat.load(target, from: roster)
            new.place(in: chat)
        }
        .task(id: roster.routineRevision(for: target.key)) {
            if let bot = target.bot { await routineChanges.read(bot, in: roster, afterTurn: false) }
        }
        .modifier(ChatBrowserWatchBinding(chat: chat, target: target, roster: roster))
        .onChange(of: chat.sendCount) {
            guard let bot = target.bot else { return }
            // Keep the receipt with this chat even if the person steps away.
            Task {
                await chat.settled()
                await routineChanges.read(bot, in: roster, afterTurn: true)
            }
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
            if url.scheme?.lowercased() == "hermie" {
                guard target.bot != nil, let requested = PhoneDestination(url: url) else { return .discarded }
                phoneDestination = requested
                return .handled
            }
            guard let id = Mentions.bot(of: url) else { return .systemAction }
            open(id)
            return .handled
        })
        .sheet(item: $phoneDestination) { screen in
            if let bot = target.bot {
                PhoneSheet(destination: screen, roster: roster, bot: bot) { id in
                    phoneDestination = nil
                    open(id)
                }
            }
        }
        .sheet(isPresented: $showsBrowserSetup) {
            NavigationStack {
                PhoneBrowserSettings(roster: roster, model: $browserSetupModel)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showsBrowserSetup = false }
                        }
                    }
            }
            .tint(theme.text)
        }
        .onChange(of: roster.loadCount) {
            phoneDestination = nil
            showsBrowserSetup = false
            browserSetupModel = nil
        }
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
        // A routine draft returns from Details without requesting the keyboard.
        .onChange(of: chat.draft.isEmpty) { _, empty in
            if isFinding, !empty { closeFind() }
        }
        // Asked for with a key (⌘F).
        .onChange(of: chat.findAsks) { openFind() }
        .onChange(of: chat.questions.clarifying != nil) { _, now in if now, isFinding { closeFind() } }
        .onChange(of: chat.phase) { _, now in if now != .loaded, isFinding { closeFind() } }
        .onDisappear {
            if chat.browserWatch.mode != .fullScreen {
                chat.leave()
            }
        }
    }

    /// Quiet first-browser-use prompt shown once per gateway `installID` when a bot browses
    /// on stock throwaway headless defaults.
    private func browserSetupCard(_ browserModel: BrowserSettingsModel, theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "globe")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(browserModel.browserUsePromptMessage)
                    .font(.footnote)
                    .foregroundStyle(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button {
                    browserSetupModel = browserModel
                    showsBrowserSetup = true
                } label: {
                    Text("Set up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    browserModel.markSetupDecided()
                } label: {
                    Text("Keep headless")
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 26)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.bubbleEdge))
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
        ChatFind.matches(of: findQuery, in: chat.transcript.compactMap { item in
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

    @ViewBuilder
    private func note(_ chat: ChatModel, _ note: ChatNote) -> some View {
        if let answer = chat.companionNotes[note.id] as? PhoneAnswer {
            PhoneAnswerView(words: note.asked, answer: answer, color: bubble, sample: roster.deviceConnections?.phone?.sample == true)
        } else if let operation = chat.deviceNotes[note.id] {
            DeviceAnswer(operation: operation, color: bubble)
        } else {
            NoteView(note: note, bot: target.speakerTitle) { chat.dismissNote(note.id) }
                .bubbleWidth()
        }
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
        case .activity(let id, _):
            if let transfers = chat.handoffs[id] { look.team = roster.activity(for: transfers) }
            break
        case .date:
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
            let sent = id < 0 ? text : look.parts.words
            if let bot = target.bot, let reference = ChatRequest.split(sent) {
                look.reference = reference.request
                look.referenceTitle = reference.request.title(for: bot, in: roster)
                look.words = reference.body
            } else {
                look.words = isFinding ? sent : chat.replyActions.summary(sent) ?? sent
            }
            // Bold, italics, code and links inside a line, as the Mac draws them, and a stored
            // message's handles as the bots they name.
            if let words = look.words, !words.isEmpty {
                let styled = !isFinding && chat.replyActions.summary(sent) != nil ? Self.plain(words) : chat.styled[item.id] ?? Self.plain(words)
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
        #if DEBUG && targetEnvironment(simulator)
        case .loaded where WatchFixture(roster: roster, target: target) != nil:
            EmptyView()
        #endif
        case .loaded where chat.items.isEmpty && !chat.isWorking && target.isDraft:
            DraftChatStart(roster: roster)
                .padding(32)
        case .loaded where chat.offersStarterIdeas && target.bot?.starter != nil:
            if let bot = target.bot, let starter = bot.starter, let look {
                ScrollView {
                    VStack(spacing: 10) {
                        BotAvatar(look, size: 88)
                        Text(verbatim: bot.title).font(.title2.bold())
                        if !bot.description.isEmpty {
                            Text(verbatim: bot.description).foregroundStyle(theme.secondaryText)
                                .multilineTextAlignment(.center).font(.subheadline)
                        }
                        VStack(spacing: 4) {
                            ForEach(starter.ideas, id: \.icon) { idea in
                                Button { chat.suggest(idea.action, for: bot, in: roster) } label: {
                                    HStack(spacing: 13) {
                                        Image(systemName: idea.icon).frame(width: 22).foregroundStyle(theme.secondaryText)
                                        Text(idea.label).multilineTextAlignment(.leading)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(minHeight: 48).contentShape(Rectangle())
                                }
                                .accessibilityHint("Fills in an editable message")
                            }
                        }
                        .buttonStyle(.plain).padding(12).padding(.horizontal, 5)
                        .background(theme.bubble, in: .rect(cornerRadius: 22)).padding(.top, 14)
                    }
                    .frame(maxWidth: 360).padding(24).frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollDismissesKeyboard(.interactively)
            }
        case .loaded where chat.items.isEmpty && !chat.isWorking && chat.sendProblem == nil && chat.questions.open.isEmpty && chat.notes.isEmpty:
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

    private func followBottomIfNeeded(was: Place, now: Place, in chat: ChatModel) {
        let awayFromEnd = landedIn == chat.viewID && now.fromEnd > 140
        if isScrolledUp != awayFromEnd { isScrolledUp = awayFromEnd }
        guard was.height != now.height || was.room != now.room, was.fromEnd < 80, now.fromEnd > 1 else { return }
        if now.height > was.height, let last = chat.transcript.last, case .bot = last {
            if let bot = scrollMemo.latestBot, bot.id == last.id, bot.height > now.room - 24 {
                scrollMemo.pendingPinBotID = nil
                position.scrollTo(y: max(0, bot.minY - 16))
                return
            }
            // Row geometry may be missing (new row) or stale (streaming row crossing the viewport
            // threshold); re-check once its own geometry callback reports the updated height.
            scrollMemo.pendingPinBotID = last.id
        }
        position.scrollTo(edge: .bottom)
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
