import HermesBotCore
import HermesBotUI
import HermesKit
import AppKit
import SwiftUI
import os

/// Where the reaction picker is open: on which stored row, with the button it floats over
/// in the window's own coordinates.
struct ReactionPickerTarget {
    let row: Int
    var anchor: CGRect
}

/// The empty-state welcome + per-draft model/reasoning pills for a brand-new regular chat.
private struct DraftChatEmptyState: View {
    let roster: RosterModel
    @State private var options: ModelOptions?
    @State private var optionsLoaded = false
    @State private var defaultReasoning: ReasoningLevel?
    @State private var isPickingModel = false
    @State private var handledModelAsks: Int
    @State private var picksWhenLoaded = false
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel) {
        self.roster = roster
        _handledModelAsks = State(initialValue: roster.modelPickAsks)
    }

    private var shownModel: ModelChoice? {
        if let picked = roster.regularState.draftModel { return picked }
        if let current = options?.current { return current }
        if let main = roster.mainBot, let model = main.model, !model.isEmpty,
           let provider = main.provider, !provider.isEmpty {
            return ModelChoice(provider: provider, model: model)
        }
        return nil
    }

    private var capabilities: ModelCapabilities? {
        guard let shown = shownModel else { return nil }
        return options?.capabilities(of: shown)
    }

    private var shownReasoning: ReasoningLevel? {
        roster.regularState.draftReasoning ?? defaultReasoning
    }

    private var modelLabel: String {
        shownModel?.model ?? roster.mainBot?.model ?? "Choose Model"
    }

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 12) {
            Text("New Chat")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(theme.text)
            if let options, !roster.regularState.cannotPickModel {
                HStack(spacing: 8) {
                    WhenHovered { isHovered in
                        Button { isPickingModel.toggle() } label: {
                            HStack(spacing: 5) {
                                Text(modelLabel)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(isHovered || isPickingModel ? theme.controlHover : theme.control, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.hairline))
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Choose the model for this chat")
                    .popover(isPresented: $isPickingModel, arrowEdge: .bottom) {
                        ModelPicker(options: options, current: shownModel) { choice in
                            roster.regularState.draftModel = choice
                            if let caps = options.capabilities(of: choice), caps.reasoning {
                                if let cur = roster.regularState.draftReasoning ?? defaultReasoning {
                                    let valid = ReasoningLevel.choices(for: caps, keeping: cur)
                                    if !valid.contains(cur), let first = valid.first {
                                        roster.regularState.draftReasoning = first
                                    }
                                }
                            } else if options.capabilities(of: choice)?.reasoning == false {
                                roster.regularState.draftReasoning = nil
                            }
                            isPickingModel = false
                        }
                        .frame(width: ModelPicker.width)
                    }

                    if let caps = capabilities, caps.reasoning,
                       !roster.cannotSetReasoning, !roster.regularState.cannotSetReasoning,
                       let level = shownReasoning ?? ReasoningLevel.choices(for: caps, keeping: nil).first {
                        WhenHovered { isHovered in
                            Menu {
                                ForEach(ReasoningLevel.choices(for: caps, keeping: level), id: \.self) { choice in
                                    Toggle(choice.title, isOn: Binding(get: { choice == level }, set: {
                                        if $0 { roster.regularState.draftReasoning = choice }
                                    }))
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text("Reasoning: \(level.title)")
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background(isHovered ? theme.controlHover : theme.control, in: Capsule())
                                .overlay(Capsule().strokeBorder(theme.hairline))
                                .contentShape(Capsule())
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("How hard Hermes thinks in this chat")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 480)
        .task(id: roster.loadCount) {
            options = nil
            defaultReasoning = nil
            optionsLoaded = false
            async let loadedOptions = roster.modelOptions(for: .draft())
            async let loadedReasoning = roster.reasoning(of: .draft())
            let (readOptions, readReasoning) = await (loadedOptions, loadedReasoning)
            guard !Task.isCancelled else { return }
            options = readOptions
            defaultReasoning = readReasoning
            optionsLoaded = true
            if picksWhenLoaded {
                picksWhenLoaded = false
                if options != nil, !roster.regularState.cannotPickModel {
                    isPickingModel = true
                }
            }
        }
        .onChange(of: roster.modelPickAsks) { _, asks in
            guard asks > handledModelAsks else { return }
            handledModelAsks = asks
            guard !roster.regularState.cannotPickModel else { return }
            if options != nil {
                isPickingModel = true
            } else if !optionsLoaded {
                picksWhenLoaded = true
            }
        }
    }
}

struct ChatView: View {
    let target: ChatTarget
    let roster: RosterModel
    @Binding var reactionPicker: ReactionPickerTarget?
    var openBrowserSettings: (() -> Void)?

    init(
        target: ChatTarget,
        roster: RosterModel,
        reactionPicker: Binding<ReactionPickerTarget?>,
        openBrowserSettings: (() -> Void)? = nil
    ) {
        self.target = target
        self.roster = roster
        _reactionPicker = reactionPicker
        self.openBrowserSettings = openBrowserSettings
    }

    init(
        bot: Bot,
        roster: RosterModel,
        reactionPicker: Binding<ReactionPickerTarget?>,
        openBrowserSettings: (() -> Void)? = nil
    ) {
        self.init(
            target: ChatTarget(bot),
            roster: roster,
            reactionPicker: reactionPicker,
            openBrowserSettings: openBrowserSettings
        )
    }
    /// Raised by Try Again. Part of the load's identity, so a retry is cancelled like any
    /// other load when another bot is selected.
    @State private var attempt = 0
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var composerHeight: CGFloat = 46
    /// The field for finding words in this chat is open, with what is typed in it and the
    /// find gone to. Belongs to this bot's chat: another bot's opens without it.
    @State private var isFinding = false
    @State private var findQuery = ""
    @State private var currentFind: ChatFind.Match?
    /// Counts goings to a find, each of which brings it into sight.
    @State private var findJumps = 0
    /// How near the top of what is shown the chat is scrolled, and whether it has been at its
    /// end since it opened.
    private enum Top { case far, near, fits }
    private struct Place: Equatable {
        let top: Top
        let atEnd: Bool
        let offset: CGFloat
        let height: CGFloat
    }
    /// Where the chat was last scrolled, and how far from its end to keep it while older rows
    /// are read in above. Not state: it changes with every step of a scroll, and nothing is
    /// drawn from it.
    private final class ScrollMemo {
        var last: Place?
        /// Older rows are on their way (`ChatModel.olderShown` as it was when asked for): when
        /// they come, what was in sight is kept in place.
        var pagingFrom: Int?
        var reads = 0
    }
    @State private var scrollMemo = ScrollMemo()
    @State private var top = Top.far
    /// The chat whose end has been reached since it opened (by `ChatModel.viewID`).
    @State private var landedIn: UUID?
    /// How wide the bot's name floating over the chat is, so the find pill keeps clear of it.
    @Environment(\.pillWidth) private var pillWidth
    /// A panel is open over the window: cards behind it take no keys or clicks.
    @Environment(\.isCovered) private var isCovered
    /// How large the chat's words are, ⌘+ and ⌘− (kept on this Mac).
    @AppStorage(TextZoom.key) private var zoom = 1.0
    /// The person's bubble takes the bot's colour, unless turned off in Settings.
    @AppStorage(SentBubble.colorKey) private var takesBotColor = true
    /// The first row said since the chat was last read, which the NEW line goes above.
    @State private var new = ChatNewLine()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How far down the chat what floats at its top right reaches, 0 with nothing there.
    @State private var floatsTo: CGFloat = 0

    private static var scrollBarWidth: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    private struct LoadKey: Hashable {
        let viewID: UUID
        let attempt: Int
    }

    var body: some View {
        let theme = Theme(scheme)
        let chat = roster.chat(for: target)
        let targetLook = target.bot.map(roster.look(for:))
        GeometryReader { pane in
            // Only once the chat is loaded: a scroll view that opens empty and fills in
            // afterwards does not land exactly on its end.
            if chat.phase == .loaded {
                let finds = isFinding ? findsIn(chat) : []
                let items = chat.transcript
                // Each command's note after what the chat ended with when it ran; at the end
                // when that is no longer shown.
                let shownIDs = Set(items.map(\.id))
                let placed = Dictionary(grouping: chat.notes.filter { $0.after.map(shownIDs.contains) ?? false }, by: { $0.after! })
                let gone = chat.notes.filter { $0.after.map { !shownIDs.contains($0) } ?? false }
                // Below the fade, and below what floats at the top right (the field for finding,
                // the card asking for a star) where that reaches further.
                let clearTop = max(Self.clearTop(isFinding), floatsTo > 0 ? floatsTo + 4 : 0)
                ScrollViewReader { scroller in
                ScrollView {
                    // Not lazy: what is shown is a page or a few of the chat's latest rows
                    // (`ChatModel.window`), and a lazy stack anchored to the bottom can come up blank.
                    VStack(spacing: 14) {
                        if target.isDraft, chat.items.isEmpty, !chat.isWorking, chat.questions.cards.isEmpty,
                           !chat.notes.isEmpty || chat.sendProblem != nil {
                            DraftChatEmptyState(roster: roster)
                                .allowsHitTesting(!isCovered)
                                .padding(.bottom, 12)
                        }
                        let lines = chat.settledQuestions
                        ForEach(lines[nil] ?? []) { QuestionLine(asked: $0) }
                        // Made while the chat was empty: before everything said since.
                        ForEach(chat.notes.filter { $0.after == nil }) { note(chat, $0) }
                        ForEach(items) { item in
                            if item.id == new.from { NewLine(size: 10.5) }
                            MessageRow(item: item, look: look(of: item, in: chat), target: target, roster: roster, chat: chat, reactionPicker: $reactionPicker)
                                .equatable()
                                // Said outright, as for a part of a reply (`ReplyPart`).
                                .alignmentGuide(HorizontalAlignment.center) { $0.width / 2 }
                                .id(item.id)
                            ForEach(lines[item.id] ?? []) { QuestionLine(asked: $0) }
                            ForEach(placed[item.id] ?? []) { note(chat, $0) }
                        }
                        ForEach(gone) { note(chat, $0) }
                        let open = chat.questions.cards
                        let shortcutsGoTo = open.first { if case .approval = $0.question.kind { true } else { false } }?.id
                        ForEach(open) { asked in
                            // Behind a panel the card takes no shortcut and no click.
                            QuestionCard(asked: asked, target: target, look: targetLook, gatewayName: roster.gatewayName ?? "the gateway",
                                         chat: chat, takesShortcuts: !isCovered && asked.id == shortcutsGoTo)
                                .disabled(isCovered)
                                .id("question-\(asked.id)")
                        }
                        if chat.browserWatch.isVisibleInChat || chat.browserWatch.mode == .fullScreen {
                            BrowserWatchView(
                                snapshot: chat.browserWatch.snapshot,
                                actions: chat.browserWatch.viewActions,
                                activity: chat.browserWatchActivity
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if chat.usedBrowserInSession, let browserPrompt = roster.browserPromptModel {
                            browserSetupCard(browserPrompt, theme: theme)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let progress = chat.progress, !chat.absorbsLiveBrowserNarration {
                            WorkingMark(progress)
                                .id(progress.began)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let bot = target.bot, let item = chat.unsentSpace {
                            SpaceRecovery(roster: roster, bot: bot, chat: chat, item: item)
                        } else if let problem = chat.sendProblem {
                            notice(problem, theme)
                                .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: Composer.width)
                    .padding(.horizontal, 24)
                    .padding(.top, 72)
                    // Room for the composer, which floats over the end of the chat.
                    .padding(.bottom, chat.cannotSend ? 28 : composerHeight + 46)
                    // At least as tall as the pane, so a short chat starts at the top while a
                    // long one opens on its newest message.
                    .frame(maxWidth: .infinity, minHeight: pane.size.height, alignment: .top)
                }
                // Anchored to the end for size changes too, so rows read in above leave what is
                // in sight where it was.
                .defaultScrollAnchor(.bottom)
                .scrollPosition($position)
                // Near the top of what is shown, however it got there (a wheel, the keys, the
                // scroll bar), once it has landed on its end (a scroll view that has just opened
                // can say it is at the top before it gets there), or when it all fits: a page
                // more of the chat's history is read in.
                .onScrollGeometryChange(for: Place.self) { geometry in
                    Place(
                        top: geometry.contentSize.height <= geometry.containerSize.height ? .fits : geometry.contentOffset.y < 600 ? .near : .far,
                        atEnd: geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 2,
                        offset: geometry.contentOffset.y, height: geometry.contentSize.height
                    )
                } action: { before, place in
                    scrollMemo.last = place
                    if place.atEnd, landedIn != chat.viewID { landedIn = chat.viewID }
                    // Rows read in above leave what was in sight where it was: as far from the
                    // end as it was the moment before they came (not when they were asked for,
                    // since the person may have scrolled meanwhile). Once, for those rows, and
                    // only once they have been shown: nothing else that grows before takes it.
                    if let from = scrollMemo.pagingFrom, chat.olderShown > from, place.height > before.height {
                        scrollMemo.pagingFrom = nil
                        position.scrollTo(y: max(0, place.height - (before.height - before.offset)))
                        // Where this pass says the chat is comes before that: not near the top.
                        return
                    }
                    // Not while older rows are on their way: the rows coming put the chat
                    // elsewhere, and saying now that it is near the top would read on at once.
                    if scrollMemo.pagingFrom == nil, top != place.top { top = place.top }
                }
                .onChange(of: chat.canLoadOlder && (top == .fits || top == .near && landedIn == chat.viewID), initial: true) { _, wants in
                    guard wants else { return }
                    // Away from the top until the chat says otherwise: the rows coming put it
                    // there, and what it last said is from before they came.
                    top = .far
                    scrollMemo.pagingFrom = chat.olderShown
                    scrollMemo.reads += 1
                    let read = scrollMemo.reads
                    Task {
                        let shown = await chat.loadOlder(target, from: roster)
                        // What came is in place: where the chat now is says whether to read on
                        // (a page that added nothing in sight changes nothing the chat would say
                        // by itself). One that did not come is not asked for again until the
                        // chat is scrolled: the gateway may be away.
                        try? await Task.sleep(for: .milliseconds(400))
                        guard scrollMemo.reads == read else { return }
                        scrollMemo.pagingFrom = nil
                        if shown, let last = scrollMemo.last, top != last.top { top = last.top }
                    }
                }

                // Anything else that moves the chat comes before keeping its place.
                .onChange(of: chat.scrollCount) { scrollMemo.pagingFrom = nil }
                .onChange(of: findJumps) { scrollMemo.pagingFrom = nil }
                .onChange(of: chat.questions.open.map(\.id)) { scrollMemo.pagingFrom = nil }
                // Where nothing floats over the chat: below the fade under the bot's name and
                // above the message box. A page's line must be there for the page to send.
                // The field for finding, while it is open, can reach below the fade.
                .environment(\.chatClear, clearTop...max(clearTop, pane.size.height - (chat.cannotSend ? 0 : composerHeight + 16)))
                // Sending shows the message, wherever the chat had been scrolled to.
                .onChange(of: chat.scrollCount) { position.scrollTo(edge: .bottom) }
                // A question the bot is waiting on is brought into sight when it comes.
                .onChange(of: chat.questions.open.map(\.id)) { before, now in
                    if now.contains(where: { !before.contains($0) }) { withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) } }
                }
                // A fresh scroll view per chat: each opens at its end, while draft promotion keeps its viewID.
                .id(chat.viewID)
                // What scrolls up under the bot's name fades out before it gets there.
                .overlay(alignment: .top) {
                    LinearGradient(
                        stops: [.init(color: theme.canvas, location: 0), .init(color: theme.canvas, location: 0.35), .init(color: theme.canvas.opacity(0), location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: Self.fade)
                    .padding(.trailing, Self.scrollBarWidth)
                    .allowsHitTesting(false)
                }
                // Older rows being read in above: over the fade, just under the bot's name
                // (which floats 10 to 48 down), so it is seen wherever the chat is scrolled.
                .overlay(alignment: .top) {
                    if chat.isLoadingOlder {
                        ProgressView().controlSize(.small)
                            .padding(.top, 58)
                            .padding(.trailing, Self.scrollBarWidth)
                            .allowsHitTesting(false)
                    }
                }
                // The find gone to is brought into sight; one that has gone from the chat
                // gives way to the newest that is left.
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
                // Each step brings its find into sight, even the one already gone to, which
                // may have been scrolled away from.
                .onChange(of: findJumps) {
                    guard let find = currentFind else { return }
                    // To the part of the message the find is in, not the whole of it: a long
                    // reply centred in the pane can have its end under the composer.
                    let item = chat.items.first { $0.id == find.item }
                    let stretch = item.flatMap { Self.shownBlocks(of: $0, in: chat) }
                        .flatMap { Self.stretches(of: $0).first { $0.blocks.contains { $0.id == find.block } } }
                    withAnimation(.easeOut(duration: 0.2)) {
                        if let stretch {
                            scroller.scrollTo(Self.partID(find.item, stretch.id), anchor: .center)
                        } else {
                            scroller.scrollTo(find.item, anchor: .center)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    let asksForTelemetry = TelemetryModel.shared.isShowingPrompt && !isCovered
                    let asksForStar = !asksForTelemetry && StarPrompt.shared.isShowing && !isCovered
                    let widest = max(
                        isFinding ? FindBar.width : 0,
                        max(asksForTelemetry ? TelemetryPromptCard.width : 0, asksForStar ? StarPromptCard.width : 0)
                    )
                    VStack(alignment: .trailing, spacing: 8) {
                        if isFinding {
                            FindBar(
                                query: $findQuery, count: finds.count,
                                place: currentFind.flatMap { finds.firstIndex(of: $0) },
                                asks: chat.findAsks,
                                step: {
                                    currentFind = ChatFind.step($0, from: currentFind, in: finds)
                                    findJumps += 1
                                },
                                close: closeFind
                            )
                            .transition(.opacity)
                        }
                        if asksForTelemetry {
                            TelemetryPromptCard(model: TelemetryModel.shared)
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6)))
                        } else if asksForStar {
                            StarPromptCard(prompt: StarPrompt.shared)
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6)))
                        }
                    }
                    // Beside the bot's name where there is room, under it where not.
                    .padding(.top, (pane.size.width - pillWidth) / 2 >= widest + 16 + Self.scrollBarWidth + 8 ? 10 : 56)
                    .padding(.trailing, 16 + Self.scrollBarWidth)
                    // How far down what floats here reaches: a page's line must be below it.
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(Self.pane)).maxY }) { floatsTo = widest > 0 ? $0 : 0 }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: asksForTelemetry)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: asksForStar)
                }
                }
            }
        }
        // Only over a chat that is showing: one still loading has nothing to find in yet.
        .onChange(of: chat.findAsks) { if chat.phase == .loaded { isFinding = true } }
        .overlay {
            switch chat.phase {
            case .loaded:
                if let bot = target.bot, let starter = bot.starter, let targetLook, chat.offersStarterIdeas {
                    VStack(spacing: 9) {
                        BotAvatar(targetLook, size: 84)
                        Text(verbatim: bot.title).font(.title2.bold())
                        if !bot.description.isEmpty {
                            Text(verbatim: bot.description).foregroundStyle(theme.secondaryText)
                                .multilineTextAlignment(.center).lineLimit(3)
                        }
                        VStack(spacing: 2) {
                            ForEach(starter.ideas, id: \.icon) { idea in
                                WhenHovered { hovered in
                                    Button { chat.suggest(idea.action, for: bot, in: roster) } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: idea.icon).frame(width: 20).foregroundStyle(theme.secondaryText)
                                            Text(idea.label)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 12).frame(minHeight: 38)
                                        .background(theme.hover.opacity(hovered ? 1 : 0), in: .rect(cornerRadius: 10))
                                        .contentShape(Rectangle())
                                    }.buttonStyle(.plain).help("Fill in an editable message")
                                }
                            }
                        }
                        .padding(7).background(theme.raised, in: .rect(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
                        .padding(.top, 12)
                    }
                    .frame(maxWidth: 308).foregroundStyle(theme.text)
                    .padding(.horizontal, 24).padding(.bottom, composerHeight)
                    .allowsHitTesting(!isCovered)
                } else if target.isDraft, chat.items.isEmpty, chat.notes.isEmpty,
                   !chat.isWorking, chat.questions.cards.isEmpty, chat.sendProblem == nil {
                    DraftChatEmptyState(roster: roster)
                        .padding(.horizontal, 24)
                        .padding(.bottom, chat.cannotSend ? 28 : composerHeight + 36)
                        .allowsHitTesting(!isCovered)
                } else {
                    EmptyView()
                }
            case .loading: ProgressView().controlSize(.small)
            case .unavailable(let reason):
                notice(reason, theme)
            case .failed(let problem):
                VStack(spacing: 8) {
                    notice(problem, theme)
                    Button("Try Again") { attempt += 1 }
                        .controlSize(.small)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if chat.phase == .loaded, !chat.cannotSend {
                VStack(spacing: -ClarifyPanel.underlap) {
                    if let asked = chat.questions.clarifying, case .clarify(let clarify) = asked.question.kind {
                        ClarifyPanel(asked: asked, clarify: clarify, target: target, questions: chat.questions)
                            .frame(maxWidth: Composer.width)
                            .disabled(isCovered)
                            // A set of its own each time, so each is seen to appear.
                            .id(asked.instance)
                    }
                    Composer(target: target, chat: chat, roster: roster)
                }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { composerHeight = $0 }
                    .padding(.horizontal, 24)
                    // A scroll bar that is always showing narrows the chat; stay in line with it.
                    .padding(.trailing, Self.scrollBarWidth)
                    .padding(.bottom, 16)
                    .id(chat.viewID)
            }
        }
        // Files dropped anywhere on the chat go in the message box, to be sent with the
        // next message.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard chat.phase == .loaded, chat.canAttach else { return false }
            let dropped = Dropped()
            let group = DispatchGroup()
            // Their places are held from now: Send waits until they are in the box.
            let held = chat.expect(providers.count)
            for provider in providers {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { dropped.add(url) }
                    group.leave()
                }
            }
            group.notify(queue: .main) { chat.attach(dropped.urls, expected: held) }
            return true
        }
        .coordinateSpace(name: Self.pane)
        .task(id: LoadKey(viewID: chat.viewID, attempt: attempt)) {
            // Opened at its latest page, however far back it was read last time.
            chat.showLatest()
            // Taken before its history is shown and counts as read.
            new.opened(target, in: chat, of: roster)
            await chat.load(target, from: roster)
            new.place(in: chat)
        }
        .task(id: "\(chat.viewID):\(roster.loadCount):\(roster.connectionGeneration):\(chat.browserWatchSessionID ?? ""):\(chat.isWorking):\(chat.isUsingBrowser):\(chat.isUsingWebBrowser)") {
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
        // On Mac, keep watching when the window stays visible beside another app; pause when hidden or off-screen.
        .onAppear {
            chat.browserWatch.setSceneActive(!NSApp.isHidden)
        }
        .onDisappear {
            if chat.browserWatch.mode != .fullScreen {
                chat.browserWatch.setSceneActive(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            chat.browserWatch.setSceneActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            chat.browserWatch.setSceneActive(true)
        }
        // The history may be read in by another reading than that one.
        .onChange(of: chat.shows) { new.place(in: chat) }
        // Older messages read in may hold the first one said since it was read.
        .onChange(of: chat.items.first?.id) { new.olderShown(in: chat) }
        // While clarifying questions are open the message box is their answer; what was
        // being typed is put aside until they go.
        .onChange(of: chat.questions.clarifying?.instance, initial: true) { _, now in chat.clarifyingChanged(to: now) }
        // A slash command that waits for the person to agree. Cancel is what Return does.
        .alert(
            chat.confirming?.title ?? "",
            isPresented: Binding(get: { chat.confirming != nil }, set: { if !$0 { chat.confirming = nil } }),
            presenting: chat.confirming
        ) { asked in
            Button("Cancel", role: .cancel) { asked.cancel() }
                .keyboardShortcut(.defaultAction)
            Button(asked.action) { asked.run() }
        } message: { asked in
            Text(asked.message)
        }
        // Not left for later: what was asked belongs to this chat as it is now.
        .onDisappear { chat.leave() }
    }

    /// The colour of the person's bubble. A regular chat has no bot of its own to take it from.
    private var sentBubble: AvatarColor {
        SentBubble.color(for: target.bot.map(roster.look(for:)), takesBotColor: takesBotColor)
    }

    private func note(_ chat: ChatModel, _ note: ChatNote) -> some View {
        NoteView(note: note, bot: target.speakerTitle) { chat.dismissNote(note.id) }
            .id("note-\(note.id)")
    }

    /// Closes the field for finding, and the caret goes back to the composer.
    private func closeFind() {
        isFinding = false
        findQuery = ""
        currentFind = nil
        chat(for: target).focus()
    }

    private func chat(for target: ChatTarget) -> ChatModel { roster.chat(for: target) }

    /// A part of a message, by its first block, to scroll to.
    static func partID(_ item: TranscriptItem.ID, _ stretch: Int) -> String { ChatFind.partID(item, stretch) }

    /// Every find in what the chat has on screen, from the top down.
    private func findsIn(_ chat: ChatModel) -> [ChatFind.Match] {
        ChatFind.matches(of: findQuery, in: chat.transcript.compactMap { item in
            Self.shownBlocks(of: item, in: chat).map { (item.id, mentioned($0, in: item)) }
        })
    }

    /// A message's blocks with each handle that names a bot drawn as that bot. Only in a
    /// bot's chat, where bots can be reached by name; and not in a message still on its way,
    /// shown as typed. Find looks through the same words the bubble shows.
    private func mentioned(_ blocks: [StyledBlock], in item: TranscriptItem) -> [StyledBlock] {
        guard case .bot = target.kind, !item.id.hasPrefix("user--"), !item.id.hasPrefix("bot--"),
              blocks.contains(where: { $0.raw.contains("@") }) else { return blocks }
        return Mentions.drawn(blocks, roster.mentionBook)
    }

    /// The blocks a message shows its words in, as its bubble lays them out.
    static func shownBlocks(of item: TranscriptItem, in chat: ChatModel) -> [StyledBlock]? {
        ChatFind.shownBlocks(of: item, in: chat)
    }

    /// What a row shows, read from the chat here so the row itself reads nothing of it.
    private func look(of item: TranscriptItem, in chat: ChatModel) -> RowLook {
        var look = RowLook(zoom: TextZoom.clamped(zoom))
        switch item {
        case .activity(let id, _):
            if let transfers = chat.handoffs[id] { look.team = roster.activity(for: transfers) }
            return look
        case .date:
            return look
        case .notice(_, let notice):
            // A message to another bot coming back: said with that bot's name and face.
            // By the bot the job's command names, or the handle Hermes said it by.
            if let delivery = notice.delivery,
               let bot = roster.bots.first(where: { $0.id == delivery.profile })
                ?? roster.bots.first(where: { delivery.handle != nil && roster.handle(of: $0) == delivery.handle }) {
                look.sender = roster.looks[bot.id] ?? bot.look
                look.senderName = bot.title
                look.senderID = bot.id
            }
            return look
        case .bot(let id, let text):
            look.reactions = chat.reactions[id] ?? []
            look.canReact = chat.canReact(id)
            look.canRetry = chat.canRetry(id)
            // A reply still arriving has an id below nothing; stored, it has its own. One
            // that arrived whole and could not then be read back stored can change no more
            // either: nothing is at work in the chat.
            look.isSettled = id >= 0 || !chat.isWorking
            look.blocks = shownMarked(item, text, in: chat)
        case .user(let id, let text):
            look.reactions = chat.reactions[id] ?? []
            look.canUndo = chat.canUndo(id)
            if id >= 0 { look.parts = chat.parts(of: text) }
            if id == chat.sentAttachmentsRow { look.onItsWay = chat.sentAttachments }
            look.bubble = sentBubble
            let words = id < 0 ? text : look.parts.words
            let parsed = ChatRequest.split(words)
            if let bot = target.bot, let parsed {
                look.requestTitle = parsed.request.title(for: bot, in: roster)
                look.requestSymbol = parsed.request.symbol
            }
            if !isFinding, let summary = chat.replyActions.summary(words) {
                look.blocks = [StyledBlock(id: 0, kind: .paragraph, raw: summary, text: AttributedString(summary))]
            } else {
                look.blocks = shownMarked(item, parsed?.body ?? words, in: chat, on: sentBubble)
            }
        case .fromBot(let id, let message):
            // What this bot made of it shows on it, as on the person's messages.
            look.reactions = chat.reactions[id] ?? []
            // Its face and name as the roster has them now; a bot no longer there keeps the
            // name it signed with.
            let sender = message.sender(among: roster.bots)
            look.sender = sender.map { roster.looks[$0.id] ?? $0.look }
            look.senderName = sender?.title ?? message.name
            look.senderID = sender?.id
            look.blocks = shownMarked(item, message.words, in: chat)
        }
        return look
    }

    /// A message's blocks as its bubble shows them, with what is found marked: on the
    /// person's bubble, so it reads on its colour.
    private func shownMarked(_ item: TranscriptItem, _ text: String, in chat: ChatModel, on bubble: AvatarColor? = nil) -> [StyledBlock] {
        // Handles are drawn as bots first, so a find is marked in the words as shown.
        let shown = mentioned(chat.styled[item.id] ?? [StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))], in: item)
        return isFinding ? ChatFind.marked(shown, in: item.id, query: findQuery, current: currentFind, theme: Theme(scheme), on: bubble) : shown
    }

    /// The chat's own space, in which a page's line is measured against `chatClear`.
    static let pane = "chat pane"
    /// How tall the fade under the bot's name is.
    static let fade: CGFloat = 84
    /// Where the part of the chat nothing floats over begins: below the fade, or below the
    /// field for finding where it sits under the bot's name (56 down, 38 tall).
    static func clearTop(_ isFinding: Bool) -> CGFloat { isFinding ? max(fade, 56 + 38 + 4) : fade }

    /// Quiet first-browser-use prompt shown once per gateway `installID` when a bot browses
    /// on stock throwaway headless defaults.
    private func browserSetupCard(_ browserModel: BrowserSettingsModel, theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(browserModel.browserUsePromptMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if let openBrowserSettings {
                    WhenHovered { isHovered in
                        Button("Set up", action: openBrowserSettings)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.text)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(isHovered ? theme.raisedHover : theme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.hairline))
                            .buttonStyle(.plain)
                    }
                }
                Button("Keep headless") {
                    browserModel.markSetupDecided()
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .buttonStyle(.plain)
            }
            .padding(.leading, 23)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }

    private func notice(_ text: String, _ theme: Theme) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(theme.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)
    }

    /// Blocks that follow one another and can be shown as one piece of text, or one block
    /// that stands by itself.
    struct Stretch: Identifiable {
        let blocks: [StyledBlock]
        let flows: Bool
        var id: Int { blocks[0].id }
    }

    static func flows(_ kind: ReplyBlock.Kind) -> Bool {
        switch kind {
        case .paragraph, .heading, .item: true
        case .code, .table, .quote, .rule, .file, .page, .wallet: false
        }
    }

    static func stretches(of blocks: [StyledBlock], galleries: Bool = false) -> [Stretch] {
        var found: [Stretch] = []
        for run in ReplyRun.group(blocks, galleries: galleries) {
            let block = run.first
            if flows(block.kind), let last = found.last, last.flows {
                found[found.count - 1] = Stretch(blocks: last.blocks + [block], flows: true)
            } else {
                found.append(Stretch(blocks: Array(run.blocks), flows: flows(block.kind)))
            }
        }
        return found
    }

    /// The blocks of one stretch as a single text: each a paragraph of it, set out as the
    /// separate blocks were.
    static func flowing(_ blocks: [StyledBlock], _ theme: Theme, zoom: CGFloat = 1, on bubble: AvatarColor? = nil) -> NSAttributedString {
        flowingText(blocks, theme, zoom: zoom, on: bubble).text
    }

    /// The same, with where the newest words are, which are painted grey over the text for
    /// a moment rather than set in it, so turning them to full colour lays nothing out again.
    /// On the person's `bubble` the words take the colour that reads on it.
    static func flowingText(_ blocks: [StyledBlock], _ theme: Theme, zoom: CGFloat = 1, on bubble: AvatarColor? = nil) -> (text: NSAttributedString, grey: NSRange?) {
        let words = NSColor(bubble?.words(theme.isDark ? .dark : .light) ?? theme.text)
        var greyFrom: Int?
        let whole = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4 * zoom
            if index > 0 { style.paragraphSpacingBefore = gap(above: block.kind, below: blocks[index - 1].kind) * zoom }
            var size: CGFloat = 14 * zoom
            var weight = NSFont.Weight.regular
            let paragraph = NSMutableAttributedString()
            switch block.kind {
            case .heading(let level):
                size = (level == 1 ? 18 : level == 2 ? 16 : 14) * zoom
                weight = .semibold
            case .item(let marker, let depth):
                // The marker ends at one stop and the words begin at the next, and lines
                // that wrap begin under the words.
                let indent = CGFloat(depth) * 19 * zoom
                let markerFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
                let width = max(12 * zoom, ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width))
                style.tabStops = [NSTextTab(textAlignment: .right, location: indent + width), NSTextTab(textAlignment: .left, location: indent + width + 7 * zoom)]
                style.headIndent = indent + width + 7 * zoom
                paragraph.append(NSAttributedString(string: "\t\(marker)\t", attributes: [
                    .font: markerFont, .foregroundColor: NSColor(theme.secondaryText),
                ]))
            default:
                break
            }
            var faceDrawnFor: MentionBook.Entry?
            for run in block.text.runs {
                var font = NSFont.systemFont(ofSize: size, weight: weight)
                var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: words]
                // A bot named by its handle: its face goes before its name, once.
                let mention = run[MentionKey.self]
                if let mention, mention != faceDrawnFor, case let shown = mention.look.onBubble(bubble, dark: theme.isDark),
                   let face = Mentions.face(shown.look, side: size, dark: shown.dark) {
                    let piece = NSMutableAttributedString(attachment: face)
                    // A narrow space that never breaks, so the face stays with its name.
                    piece.append(NSAttributedString(string: "\u{202F}"))
                    piece.addAttribute(.font, value: font, range: NSRange(location: 0, length: piece.length))
                    if let link = Mentions.link(to: mention.id) { piece.addAttribute(.link, value: link, range: NSRange(location: 0, length: piece.length)) }
                    paragraph.append(piece)
                }
                faceDrawnFor = mention
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.code) { font = NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight) }
                    if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                    if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                    if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                }
                if let link = run.link {
                    attributes[.link] = link
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                } else if let mention, let link = Mentions.link(to: mention.id) {
                    // A bot's name leads to its chat: the pointing hand, and nothing drawn.
                    attributes[.link] = link
                }
                if bubble != nil {
                    // The find gone to has a ground of its own, and words that read on it.
                    if let found = run.foregroundColor { attributes[.foregroundColor] = NSColor(found) }
                } else if run.foregroundColor != nil, greyFrom == nil {
                    // The newest words, in grey for a moment: painted over, from here to the end.
                    greyFrom = whole.length + paragraph.length
                }
                // A find in the chat.
                if let behind = run.backgroundColor { attributes[.backgroundColor] = NSColor(behind) }
                attributes[.font] = font
                // A line break inside a block stays inside its paragraph: as a new paragraph
                // it would begin at the edge, losing a list item's indent.
                let words = String(block.text[run.range].characters).replacingOccurrences(of: "\n", with: "\u{2028}")
                paragraph.append(NSAttributedString(string: words, attributes: attributes))
            }
            if index < blocks.count - 1 { paragraph.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: size)])) }
            paragraph.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: paragraph.length))
            whole.append(paragraph)
        }
        return (whole, greyFrom.map { NSRange(location: $0, length: whole.length - $0) })
    }

    /// The room between two blocks of a reply: items of a list sit close, a heading stands off.
    static func gap(above kind: ReplyBlock.Kind, below previous: ReplyBlock.Kind) -> CGFloat {
        switch (previous, kind) {
        case (.item, .item): 5
        case (_, .heading): 16
        case (.heading, _): 6
        default: 10
        }
    }

}

/// What one row of the chat shows, worked out by the chat once per redraw. A row is drawn
/// again only when this changes.
struct RowLook: Equatable {
    var team: [TeamActivity.Entry] = []
    var requestTitle: String?
    var requestSymbol: String?
    /// The blocks its words are shown in, with any finds marked. Nil for a date or a line
    /// about tools used.
    var blocks: [StyledBlock]?
    /// The colour of the bubble, for what the person sent.
    var bubble = AvatarColor.ink
    var reactions: [Reaction] = []
    var canReact = false
    var canRetry = false
    var canUndo = false
    /// A reply that can change no more: stored, or arrived whole with nothing at work.
    var isSettled = true
    /// What went with the person's stored message, and what is on its way with theirs.
    var parts = SentParts(stored: "")
    var onItsWay: [PickedFile] = []
    /// For what another bot said: its face, where it is still on the gateway, and its name.
    var sender: AvatarLook?
    var senderName = ""
    /// That bot, where it is one on this gateway: a click on its name goes to its chat.
    var senderID: Bot.ID?
    var zoom: CGFloat = 1
}

/// A bot's face and name where they stand for the bot: a click goes to its chat, under the
/// pointing hand and with nothing else drawn. A bot that is not on this gateway is only shown.
struct ToBot<Label: View>: View {
    let id: Bot.ID?
    let roster: RosterModel
    @ViewBuilder let label: Label

    var body: some View {
        if let id {
            Button { roster.selectedID = id } label: { HStack(spacing: 5) { label }.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .pointerStyle(.link)
        } else {
            HStack(spacing: 5) { label }
        }
    }
}

/// One row of the chat. A view of its own, compared by what it shows, so that a redraw of
/// the chat (its pane resizing as the sidebar opens or closes, a word arriving in another
/// message, a find typed) leaves every row it does not change as it was, without building
/// or measuring its text again. It reads nothing of the chat as it draws: the chat hands
/// it everything, so a change elsewhere in the chat does not reach it.
struct MessageRow: View, Equatable {
    let item: TranscriptItem
    let look: RowLook
    let target: ChatTarget
    let roster: RosterModel
    let chat: ChatModel
    @Binding var reactionPicker: ReactionPickerTarget?
    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (a: MessageRow, b: MessageRow) -> Bool {
        a.item == b.item && a.look == b.look && a.target == b.target && a.roster === b.roster && a.chat === b.chat
    }

    var body: some View {
        let theme = Theme(scheme)
        switch item {
        case .date(let date):
            // More room above than below, so the time belongs to what follows it.
            Text(ChatDate.text(for: date))
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .padding(.top, 14)
                .padding(.bottom, 6)
        case .activity(_, let tools):
            let other = look.team.isEmpty ? tools : tools.filter { $0 != "message_agent" }
            VStack(alignment: .leading, spacing: 0) {
                if !other.isEmpty { CompletedWork(other.map { ShownText.visible($0, oneLine: true) }) }
                if !look.team.isEmpty {
                    TeamActivity(look.team) { id in roster.selectedID = id }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        case .notice(_, let notice):
            // Hermes telling the bot its background work moved on: a quiet line, as Hermes's
            // own app shows it, never the person's bubble. The command it ran is on hover.
            HStack(spacing: 5) {
                if let delivery = notice.delivery, !look.senderName.isEmpty {
                  ToBot(id: look.senderID, roster: roster) {
                    // Another bot's answer arriving, or not: its face and what came of it,
                    // and never the command that carried the message.
                    if let sender = look.sender { BotAvatar(sender, size: 14) }
                    let name = ShownText.visible(look.senderName, oneLine: true)
                    let words = switch delivery.outcome {
                    case .answered: "\(name) answered"
                    case .delivered: "Delivered to \(name)"
                    case .unanswered: "\(name) didn't answer"
                    case .unknown: "A message to \(name) ended"
                    }
                    Text(verbatim: words)
                        .lineLimit(1)
                  }
                } else {
                    Text(notice.summary)
                        .lineLimit(1)
                }
                if let command = notice.command {
                    Text("·")
                    Text(verbatim: ShownText.visible(command, oneLine: true))
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: 560)
            .help(notice.command.map { ShownText.visible($0, oneLine: true) } ?? "")
        case .fromBot(_, let message):
            // What another bot said to this one. Hermes stores it as the person's, but they
            // did not say it: it sits on the bots' side under "From <bot>" and the sender's
            // face, outlined and not filled, so three voices read by side and fill alone:
            // the person's filled on the right, this bot's filled on the left, another
            // bot's outlined on the left.
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    ToBot(id: look.senderID, roster: roster) {
                        if let sender = look.sender { BotAvatar(sender, size: 16) }
                        Text(verbatim: "From \(ShownText.visible(look.senderName, oneLine: true))")
                    }
                    if !message.wantsReply {
                        Text("· No reply needed")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .lineLimit(1)
                .padding(.leading, 4)
                WithActions(
                    text: message.words, isLeading: true,
                    turnAction: nil,
                    hasReactions: !look.reactions.isEmpty,
                    reactionPicker: $reactionPicker
                ) {
                    NoWiderThan(width: 560) {
                        bubble(theme)
                            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(theme.bubbleEdge))
                            .reactions(look.reactions, isLeading: true, canChange: false, speaker: target.isRegular ? "Hermes" : "the bot") { _ in }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .bot(let id, let text):
            WithActions(
                text: text, isLeading: true,
                canReact: look.canReact,
                turnAction: look.canRetry ? .retry { chat.retry(target, through: roster) } : nil,
                hasReactions: !look.reactions.isEmpty,
                reactionPicker: $reactionPicker,
                reactionRow: id
            ) {
                // As wide as its words and no wider than 560, so the buttons sit beside it.
                NoWiderThan(width: 560) {
                    bubble(theme)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 15))
                        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(theme.bubbleEdge))
                        .reactions(look.reactions, isLeading: true, canChange: look.canReact, speaker: target.isRegular ? "Hermes" : "the bot") {
                            chat.react($0, to: id, of: target, through: roster)
                        }
                }
            }
        case .user(let id, let text):
            // As the gateway stores it, a message holds more than was typed: what was
            // attached is shown as what it is, and the rest is for the bot.
            // Only a stored message is read for what went with it. One on its way is the
            // words as typed, whatever they say.
            let parts = look.parts
            let sent = id < 0 ? text : parts.words
            let words = ChatRequest.split(sent)?.body ?? sent
            // The one on its way shows what was picked; a stored one, what the gateway has.
            let onItsWay = look.onItsWay
            VStack(alignment: .trailing, spacing: 6) {
                if let title = look.requestTitle, let symbol = look.requestSymbol {
                    Label(title, systemImage: symbol).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText).lineLimit(1)
                }
                if !onItsWay.isEmpty || !parts.images.isEmpty || !parts.files.isEmpty {
                    if words.isEmpty {
                        // A message that was only what went with it still takes Undo.
                        WithActions(
                            text: "", isLeading: false,
                            turnAction: look.canUndo ? .undo { chat.undo(target, through: roster) } : nil,
                            hasReactions: !look.reactions.isEmpty,
                            reactionPicker: $reactionPicker
                        ) {
                            SentAttachments(picked: onItsWay, images: parts.images, files: parts.files, target: target, roster: roster, color: look.bubble)
                                .reactions(look.reactions, isLeading: false, canChange: false, speaker: target.isRegular ? "Hermes" : "the bot") { _ in }
                        }
                    } else {
                        SentAttachments(picked: onItsWay, images: parts.images, files: parts.files, target: target, roster: roster, color: look.bubble)
                    }
                }
                if !words.isEmpty {
                    WithActions(
                        text: words, isLeading: false,
                        turnAction: look.canUndo ? .undo { chat.undo(target, through: roster) } : nil,
                        hasReactions: !look.reactions.isEmpty,
                        reactionPicker: $reactionPicker
                    ) {
                        NoWiderThan(width: 560) {
                            // The colour of the bot being talked to.
                            bubble(theme, sent: look.bubble)
                                .background(look.bubble.fill(scheme), in: RoundedRectangle(cornerRadius: 18))
                                // The bot's reactions to it; the person reacts to the bot's.
                                .reactions(look.reactions, isLeading: false, canChange: false, speaker: target.isRegular ? "Hermes" : "the bot") { _ in }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func bubble(_ theme: Theme, sent: AvatarColor? = nil) -> some View {
        let blocks = look.blocks ?? []
        let zoom = look.zoom
        // Paragraphs, headings and list items that follow one another are one piece of
        // text, so a drag selects across them. Code, tables, quotes and rules stand apart.
        let stretches = ChatView.stretches(of: blocks, galleries: target != nil && look.isSettled)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(stretches.enumerated()), id: \.element.id) { index, stretch in
                ReplyPart(blocks: stretch.blocks, flows: stretch.flows, zoom: zoom, isSettled: look.isSettled,
                          itemID: item.id, target: target, roster: roster, chat: chat, bubble: sent)
                    .equatable()
                // As tall as its words need at this width: with more than one block, a
                // long paragraph was otherwise cut to a line with an ellipsis.
                .fixedSize(horizontal: false, vertical: true)
                // For finding: what to bring into sight.
                .id(ChatView.partID(item.id, stretch.id))
                .padding(.top, index == 0 ? 0 : ChatView.gap(above: stretch.blocks[0].kind, below: stretches[index - 1].blocks.last!.kind) * zoom)
            }
        }
        .font(.system(size: 14 * zoom))
        .lineSpacing(4 * zoom)
        .foregroundStyle(theme.text)
        .textSelection(.enabled)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
    }

}

/// One stretch of a message: paragraphs, headings and list items as one piece of text, or
/// a block that stands by itself. A view of its own, compared by what it shows, so that as
/// a reply arrives only the stretch that changed is built and laid out again.
struct ReplyPart: View, Equatable {
    let blocks: [StyledBlock]
    let flows: Bool
    let zoom: CGFloat
    let isSettled: Bool
    let itemID: TranscriptItem.ID
    /// The chat it is in; none in a group chat, whose words name no files to show.
    let target: ChatTarget?
    let roster: RosterModel
    let chat: ChatModel?
    /// The colour of the bubble it is in, for what the person said.
    var bubble: AvatarColor?
    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (a: ReplyPart, b: ReplyPart) -> Bool {
        a.flows == b.flows && a.zoom == b.zoom && a.isSettled == b.isSettled && a.itemID == b.itemID
            && a.blocks == b.blocks && a.target == b.target && a.roster === b.roster && a.chat === b.chat && a.bubble == b.bubble
    }

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if flows {
                let flowing = ChatView.flowingText(blocks, theme, zoom: zoom, on: bubble)
                FlowingText(flowing.text, grey: flowing.grey, selection: bubble == nil ? nil : .init(ground: theme.findCurrent, words: theme.text))
            } else if blocks.count > 1, let target {
                let picture: (String) -> AnyView = { path in
                    AnyView(HandedFile(path: path, target: target, roster: roster, tile: true).id(path))
                }
                if let format = blocks[0].presentation {
                    ReplyTableCard(format, table: blocks[0].raw, theme: theme, picture: { picture(blocks[$0 + 1].raw) })
                        .measureReply(.card(format))
                        .id(blocks[0].raw)
                } else {
                    ReplyGallery(paths: blocks.map(\.raw), picture: picture)
                        .measureReply(.gallery)
                }
            } else {
                block(blocks[0], theme, zoom: zoom)
            }
        }
        // Where its leading edge is, said outright, as it would be found: otherwise every
        // pass over the chat asks all the way down for it, which SwiftUI does not keep, and
        // measures a code block or table both as it fits and as it scrolls.
        .alignmentGuide(.leading) { _ in 0 }
    }

    /// A box for what can be wider than the bubble: as wide as what is in it when that
    /// fits, and scrolling sideways when it does not.
    private func wide(_ theme: Theme, fill: Color, edge: Color, @ViewBuilder content: () -> some View) -> some View {
        let content = content()
        return ViewThatFits(in: .horizontal) {
            content
            // What scrolls under the corners is cut to them.
            ScrollView(.horizontal) { content }
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .background(fill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(edge))
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func block(_ block: StyledBlock, _ theme: Theme, zoom: CGFloat = 1) -> some View {
        switch block.kind {
        case .wallet(let kind):
            if isSettled, let target, let chat, bubble == nil {
                WalletButton(access: roster.walletAccess(for: target, chat: chat, prompt: itemID), kind: kind)
            } else {
                Text(block.text)
            }
        case .paragraph:
            Text(block.text)
        case .heading(let level):
            Text(block.text)
                .font(.system(size: (level == 1 ? 18 : level == 2 ? 16 : 14) * zoom, weight: .semibold))
        case .item(let marker, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 7 * zoom) {
                Text(marker)
                    .monospacedDigit()
                    .foregroundStyle(theme.secondaryText)
                    .frame(minWidth: 12 * zoom, alignment: .trailing)
                Text(block.text)
            }
            .padding(.leading, CGFloat(depth) * 19 * zoom)
        case .code:
            wide(theme, fill: theme.codeBlock, edge: theme.bubbleEdge) {
                Text(block.text)
                    .font(.system(size: 12.5 * zoom, design: .monospaced))
                    .lineSpacing(3 * zoom)
                    .fixedSize()
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
            }
        case .table:
            if isSettled, !block.showsSearchMatches, let format = block.presentation, format.isAction,
               let chat, let target, bubble == nil,
               let action = chat.replyActions.state(itemID, block: block.id) {
                switch action {
                case .earlier, .updated:
                    Label(action == .earlier ? (format == .purchase ? "Earlier quote" : "Earlier " + format.preview.lowercased()) : "Updated above",
                          systemImage: format.actionSymbol)
                        .font(.footnote).foregroundStyle(theme.secondaryText)
                case .ready(let proposal), .requested(let proposal):
                    MacActionCardBlock(
                        format: format,
                        proposal: proposal,
                        requested: action == .requested(proposal),
                        itemID: itemID,
                        blockID: block.id,
                        target: target,
                        chat: chat,
                        roster: roster,
                        theme: theme
                    )
                }
            } else if isSettled, !block.showsSearchMatches, let format = block.presentation,
               let card = ReplyTableCard(format, table: block.raw, theme: theme) {
                card.measureReply(.card(format)).id(block.raw)
            } else {
                wide(theme, fill: .clear, edge: theme.hairline) {
                    Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 0) {
                        ForEach(Array(block.cells.enumerated()), id: \.offset) { index, row in
                            if index > 0 {
                                // Across every column, however many there are.
                                theme.hairline.frame(height: 1)
                                    .gridCellUnsizedAxes(.horizontal)
                                    .gridCellColumns(max(row.count, 1))
                            }
                            GridRow {
                                ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                    NoWiderThan(width: 240) {
                                        Text(cell).fontWeight(index == 0 ? .semibold : .regular)
                                    }
                                    .gridColumnAlignment(.leading)
                                    .padding(.vertical, 7)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 2)
                }
            }
        case .quote:
            Text(block.text)
                .foregroundStyle(theme.secondaryText)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1).fill(theme.secondaryText.opacity(0.45)).frame(width: 2)
                }
        case .rule:
            theme.hairline.frame(height: 1).padding(.vertical, 4)
        case .file:
            // A view of its own for each file: what one fetched is never shown for another
            // whose name took its place.
            if let target {
                HandedFile(path: block.raw, target: target, roster: roster, isSettled: isSettled)
                    .id(block.raw)
            } else {
                Text(verbatim: block.raw)
            }
        case .page:
            if let target, let chat {
                InlinePage(path: block.raw, target: target, roster: roster, chat: chat, key: ChatModel.pageKey(itemID, block.id), isSettled: isSettled)
                    .lineSpacing(4)
                    .id(block.raw)
            } else {
                Text(verbatim: block.raw)
            }
        }
    }
}

/// Lets what is in it be as narrow as it likes and no wider than `width`, wrapping there,
/// and says truly how tall that makes it. (A frame with a maximum width does not, when
/// nothing outside limits the width: it answers with the height of one long line.)
private struct NoWiderThan: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? width, width), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// A message with small buttons beside it, shown while the pointer is on the message's row,
/// as the reference shows its message actions. Copy takes the whole message as written
/// (selecting with the pointer takes one block of a reply at a time). On a bot's reply, Add
/// reaction; on the latest turn, Retry or Undo.
struct WithActions<Bubble: View>: View {
    /// Retry on the bot's last answer, or Undo on the person's last message.
    enum TurnAction {
        case retry(() -> Void)
        case undo(() -> Void)
    }

    let text: String
    /// The bubble sits at the leading edge, as a bot's does, with the buttons after it.
    let isLeading: Bool
    /// This row can take the person's reaction.
    var canReact = false
    var turnAction: TurnAction? = nil
    /// Reaction pills hang under the bubble, and the buttons line up with the bubble, not them.
    var hasReactions = false
    @Binding var reactionPicker: ReactionPickerTarget?
    /// The stored row a reaction would go on. Nil for the person's own messages.
    var reactionRow: Int? = nil
    @ViewBuilder let bubble: Bubble
    @State private var isHovered = false
    @State private var copied = 0
    @State private var showsCopied = false
    /// Where Add reaction is in the window, so the floating capsule can follow it.
    @State private var reactAt = CGRect.zero
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPicking: Bool {
        guard let reactionRow else { return false }
        return reactionPicker?.row == reactionRow
    }

    var body: some View {
        let theme = Theme(scheme)
        HStack(alignment: .bottom, spacing: 6) {
            if !isLeading { Spacer(minLength: 0) }
            if !isLeading { buttons(theme) }
            bubble
            if isLeading { buttons(theme) }
            if isLeading { Spacer(minLength: 0) }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onChange(of: isHovered) { if !isHovered, !isPicking { reactAt = .zero } }
        // Reacting stopped being possible with the picker up: it goes, and does not come back
        // by itself.
        .onChange(of: canReact) { if !canReact, isPicking { reactionPicker = nil } }
        .onDisappear { if isPicking { reactionPicker = nil } }
        .task(id: copied) {
            guard copied > 0 else { return }
            showsCopied = true
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { showsCopied = false }
        }
    }

    /// From the bubble outward, as the sketches have them: a reply's Add reaction, then Retry,
    /// then Copy; Copy, then Undo, before the person's message.
    private func buttons(_ theme: Theme) -> some View {
        HStack(spacing: 2) {
            if !isLeading { turnButton(theme) }
            if !isLeading { copyButton(theme) }
            if isLeading { reactButton(theme) }
            if isLeading { turnButton(theme) }
            if isLeading { copyButton(theme) }
        }
        .padding(.bottom, hasReactions ? 19 : 0)
        // Kept while the picker it opened is up, or the picker would lose its place.
        .opacity(isHovered || showsCopied || isPicking ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
    }

    @ViewBuilder private func reactButton(_ theme: Theme) -> some View {
        if canReact, let reactionRow {
            let button = ActionButton(symbol: "smiley", label: "Add reaction", isLit: isPicking) {
                if isPicking {
                    reactionPicker = nil
                } else {
                    reactionPicker = ReactionPickerTarget(row: reactionRow, anchor: reactAt)
                }
            }
            if isHovered || isPicking {
                button
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(appWindowSpace))
                    } action: { frame in
                        reactAt = frame
                        // A keyboard-opened picker first learns where its button is; after that,
                        // scrolling or a change in layout closes it rather than leaving it behind.
                        if isPicking {
                            if reactionPicker?.anchor == .zero { reactionPicker?.anchor = frame }
                            else if reactionPicker?.anchor != frame { reactionPicker = nil }
                        }
                    }
            } else {
                button
            }
        }
    }

    @ViewBuilder private func turnButton(_ theme: Theme) -> some View {
        switch turnAction {
        case .retry(let retry)?: ActionButton(symbol: "arrow.clockwise", label: "Retry", size: 12.5, action: retry)
        case .undo(let undo)?: ActionButton(symbol: "arrow.uturn.backward", label: "Undo", size: 12.5, action: undo)
        case nil: EmptyView()
        }
    }

    @ViewBuilder private func copyButton(_ theme: Theme) -> some View {
        if !text.isEmpty { copyButtonItself(theme) }
    }

    private func copyButtonItself(_ theme: Theme) -> some View {
        ActionButton(symbol: showsCopied ? "checkmark" : "square.on.square", label: showsCopied ? "Copied" : "Copy message") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(isLeading ? ReplyFormat.copyText(text) : text, forType: .string)
            copied += 1
        }
    }
}

/// One of a message's small round buttons.
private struct ActionButton: View {

    let symbol: String
    let label: String
    var isLit = false
    var size: CGFloat = 11
    let action: () -> Void
    @State private var isOver = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Button(action: action) {
            Group {
                // The system's smiley comes filled here whatever is asked; the reference's
                // icons are all outlines, so this one is drawn.
                if symbol == "smiley" { SmileyIcon() } else { Image(systemName: symbol).font(.system(size: size, weight: .medium)) }
            }
                .foregroundStyle(isOver || isLit ? theme.text : theme.secondaryText)
                .frame(width: 26, height: 26)
                .background(theme.hover.opacity(isOver || isLit ? 1 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isOver = $0 }
        .accessibilityLabel(label)
        .help(label)
    }
}

/// An outline smiley, the size and weight of the symbols beside it.
private struct SmileyIcon: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let unit = side / 13
            let face = CGRect(x: (size.width - side) / 2 + 0.75 * unit, y: (size.height - side) / 2 + 0.75 * unit, width: side - 1.5 * unit, height: side - 1.5 * unit)
            let shading = GraphicsContext.Shading.foreground
            context.stroke(Path(ellipseIn: face), with: shading, lineWidth: 1.3 * unit)
            for x in [face.midX - 2.2 * unit, face.midX + 2.2 * unit] {
                context.fill(Path(ellipseIn: CGRect(x: x - 0.8 * unit, y: face.midY - 2.4 * unit, width: 1.6 * unit, height: 1.6 * unit)), with: shading)
            }
            var mouth = Path()
            mouth.addArc(center: CGPoint(x: face.midX, y: face.midY + 0.4 * unit), radius: 3 * unit,
                         startAngle: .degrees(25), endAngle: .degrees(155), clockwise: false)
            context.stroke(mouth, with: shading, style: StrokeStyle(lineWidth: 1.3 * unit, lineCap: .round))
        }
        .frame(width: 12, height: 12)
    }
}

/// An emoji to react with, in the picker.
private struct EmojiChoice: View {
    let emoji: String
    let isChosen: Bool
    let action: () -> Void
    @State private var isOver = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let theme = Theme(scheme)
        Button(action: action) {
            Text(emoji)
                .font(.system(size: 16))
                .frame(width: 30, height: 30)
                .background(theme.hover.opacity(isOver || isChosen ? 1 : 0), in: Circle())
                .scaleEffect(isOver && !reduceMotion ? 1.14 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isOver)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isOver = $0 }
        .accessibilityLabel(isChosen ? "\(emoji), your reaction" : emoji)
    }
}

/// The reactions as a floating capsule, in the look of the bot's name pill.
struct ReactionCapsule: View {
    static let width: CGFloat = 200
    static let height: CGFloat = 38

    let row: Int
    let target: ChatTarget
    let roster: RosterModel
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    init(row: Int, target: ChatTarget, roster: RosterModel, close: @escaping () -> Void) {
        self.row = row
        self.target = target
        self.roster = roster
        self.close = close
    }

    init(row: Int, bot: Bot, roster: RosterModel, close: @escaping () -> Void) {
        self.init(row: row, target: ChatTarget(bot), roster: roster, close: close)
    }

    var body: some View {
        let theme = Theme(scheme)
        let chat = roster.chat(for: target)
        HStack(spacing: 2) {
            ForEach(ChatModel.quickReactions, id: \.self) { emoji in
                EmojiChoice(emoji: emoji, isChosen: emoji == chat.myReaction(on: row)) {
                    close()
                    chat.react(emoji, to: row, of: target, through: roster)
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .frame(width: Self.width, height: Self.height)
        .background(theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
        .onExitCommand(perform: close)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reactions")
    }
}

extension View {
    /// Reactions as small pills on the bubble's bottom edge, at its leading corner for a bot's
    /// reply and its trailing one for the person's message. One emoji from both sides is one
    /// pill with a count. The person's own is lit, and a click on it takes it off.
    @ViewBuilder
    func reactions(_ reactions: [Reaction], isLeading: Bool, canChange: Bool, speaker: String = "the bot", change: @escaping (String) -> Void) -> some View {
        if reactions.isEmpty {
            self
        } else {
            self
                .overlay(alignment: isLeading ? .bottomLeading : .bottomTrailing) {
                    ReactionPills(reactions: reactions, canChange: canChange, speaker: speaker, change: change)
                        .padding(.horizontal, 10)
                        .offset(y: 20)
                }
                .padding(.bottom, 19)
        }
    }
}

private struct ReactionPills: View {
    let reactions: [Reaction]
    let canChange: Bool
    let speaker: String
    let change: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    /// One emoji's pill. The person's own is lit: a step darker than the bot's, with a firmer
    /// edge, in light as in dark.
    private func pill(_ emoji: String, count: Int, isMine: Bool, isOver: Bool, _ theme: Theme) -> some View {
        HStack(spacing: 4) {
            Text(emoji).font(.system(size: 13))
            if count > 1 {
                Text("\(count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.secondaryText)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(isOver ? theme.reactionHover : isMine ? theme.chosen : theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(isMine ? (isOver ? theme.reactionHoverEdge : theme.text.opacity(0.16)) : theme.hairline))
        // A ring of the page's own colour, so the pill sits clear of the bubble's edge.
        .background(Capsule().stroke(theme.canvas, lineWidth: 3))
    }

    var body: some View {
        let theme = Theme(scheme)
        let capSpeaker = speaker == "Hermes" ? "Hermes" : "The bot"
        // In the order first given, one pill to each emoji.
        let emoji = reactions.map(\.emoji).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        HStack(spacing: 4) {
            ForEach(emoji, id: \.self) { one in
                let from = reactions.filter { $0.emoji == one }
                let isMine = from.contains(where: \.isPersons)
                let who = isMine ? (from.count > 1 ? "You and \(speaker)" : "You") : capSpeaker
                if isMine, canChange {
                    WhenHovered { isOver in
                        Button { change(one) } label: { pill(one, count: from.count, isMine: true, isOver: isOver, theme) }
                            .buttonStyle(.plain)
                    }
                    .help(from.count > 1 ? "You and \(speaker). Click to remove yours." : "Your reaction. Click to remove it.")
                    .accessibilityLabel("\(one), \(who). Remove your reaction")
                } else {
                    pill(one, count: from.count, isMine: isMine, isOver: false, theme)
                        .help(isMine ? (from.count > 1 ? "You and \(speaker)" : "Your reaction") : "\(capSpeaker)'s reaction")
                        .accessibilityLabel("\(one), \(who)")
                }
            }
        }
    }
}

/// Where a message is typed. It floats over the end of the chat.
private struct Composer: View {
    /// The chat column and the composer share one width.
    static let width: CGFloat = 960

    let target: ChatTarget
    @Bindable var chat: ChatModel
    let roster: RosterModel
    @FocusState private var isFocused: Bool
    /// The caret was in the box when the questions' answer went.
    @State private var caretWasHere = false
    @State private var pasteWatch: Any?
    @State private var pasteGate = PasteGate()
    /// The command lit in the slash menu, by name, and asks to bring it into sight.
    @State private var litCommand: String?
    @State private var menuScrollAsks = 0
    /// What the box held when Escape closed the slash menu: it stays closed until that changes.
    @State private var menuClosedAt: String?
    /// Where the pointer was when the menu opened. Until it moves, it lights nothing: a menu
    /// opening under a resting pointer must not choose what Return then runs.
    @State private var pointerAtOpen: CGPoint?
    /// The lit row of the menu of bots to name, and what the box held when Escape closed it.
    @State private var mentionChoice = 0
    @State private var mentionClosedAt: String?
    /// The caret stands at the end of the box with nothing selected, as far as is known: the
    /// menu of bots is for a name being typed there, and takes no keys while the person is
    /// editing further up.
    @State private var caretAtEnd = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var isCovered

    /// The other bots that answer to a handle being typed at the end of the box, in a bot's
    /// chat: a bot can be asked to write to another by name. Empty when no name is being typed.
    private var mentions: [Bot] {
        guard !isCovered, caretAtEnd, menu == nil, clarifying == nil, chat.confirming == nil, chat.draft != mentionClosedAt,
              let typed = GroupMention.typing(in: chat.draft) else { return [] }
        // No more than fit above the box: typing narrows them.
        return Array(roster.mentionChoices(for: typed, in: target).prefix(Self.mostMentions))
    }

    private static let mostMentions = 7

    private func chooseMention(_ bot: Bot) {
        chat.draft = GroupMention.finish(chat.draft, with: roster.handle(of: bot))
        mentionChoice = 0
        isFocused = true
        // The caret goes after the name and its space, to go on typing, once the box has
        // taken the new words: left to itself it can stay where the @ was.
        DispatchQueue.main.async {
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        }
    }

    /// The set of clarifying questions the message box answers while it is open, and
    /// while its answer is on its way (the box then takes nothing).
    private var clarifying: ChatQuestions.Asked? { chat.questions.clarifying }

    /// The questions' answer has gone and the box waits for the gateway.
    private var clarifyAnswering: Bool { clarifying.map { $0.state != .open } ?? false }

    /// What the empty box says: what it is for while clarifying questions are open.
    private var placeholder: String {
        guard let asked = clarifying, case .clarify(let clarify) = asked.question.kind else {
            return target.isRegular ? "Message Hermes" : "Message \(target.displayTitle)"
        }
        let question = clarify.questions[min(chat.questions.progress(of: asked).place, clarify.questions.count - 1)]
        if question.choices.isEmpty { return "Type your answer" }
        if question.multiSelect { return "Add your own answer, or leave this blank to use the selected options" }
        return "Type your own answer, or leave this blank to use the selected option"
    }

    /// Answers the question showing in the panel over the box with what is typed, or with
    /// what is picked when nothing is.
    private func answerClarifying() {
        if chat.questions.answerShowing(with: chat.draft, for: target) { chat.draft = "" }
    }

    /// The commands the slash menu shows for what is typed, or nil when it is not open.
    private var menu: [SlashCommand]? {
        // Not while the box answers the bot's questions: what is typed there is the answer.
        guard !isCovered, chat.draft != menuClosedAt, chat.confirming == nil, clarifying == nil else { return nil }
        return SlashCommand.matching(
            chat.draft,
            offered: ChatModel.offeredCommands(for: target, roster: roster),
            includeRegularExtras: target.isRegular
        )
    }

    /// The lit command: the one named while it is still listed, otherwise the first.
    private func lit(in menu: [SlashCommand]) -> SlashCommand? {
        menu.first { $0.name == litCommand } ?? menu.first
    }

    /// Return or a click: a command that wants words after it is put in the box to type
    /// them; any other runs at once.
    private func choose(_ command: SlashCommand) {
        litCommand = nil
        if command.waitsForWords {
            chat.draft = "/\(command.name) "
        } else {
            chat.draft = "/\(command.name)"
            chat.submit(to: target, through: roster)
        }
        isFocused = true
    }

    /// The bot lit in the menu of bots, or nil when it is not open.
    private var litMention: Bot? {
        let offered = mentions
        return offered.isEmpty ? nil : offered[min(mentionChoice, offered.count - 1)]
    }

    /// A key by itself. The bots menu takes its keys only so: with Shift, Option or Command
    /// they are the box's own.
    private static func isPlain(_ press: KeyPress) -> Bool {
        press.modifiers.subtracting([.numericPad, .function]).isEmpty
    }

    private func moveInMentions(_ step: Int) -> KeyPress.Result {
        let offered = mentions
        guard !offered.isEmpty else { return .ignored }
        mentionChoice = (min(mentionChoice, offered.count - 1) + step + offered.count) % offered.count
        return .handled
    }

    private func moveInMenu(_ step: Int, _ menu: [SlashCommand]) {
        guard let lit = lit(in: menu), let at = menu.firstIndex(of: lit) else { return }
        litCommand = menu[(at + step + menu.count) % menu.count].name
        menuScrollAsks += 1
    }

    private var canSend: Bool {
        let reference = chat.draftReference(for: target)
        let hasWords = !(reference?.body ?? chat.draft).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if reference != nil && !hasWords { return false }
        if reference?.request.team != nil && chat.isWorking { return false }
        // Words can join an answer under way; what is attached needs a message of its own.
        guard chat.filesBeingRead == 0 else { return false }
        // Not while a command is opening the chat: a fresh message would wait on it.
        guard !chat.approvalsHeld else { return false }
        return chat.isWorking ? chat.canAddToTurn && hasWords : chat.commandOpen == nil && (hasWords || !chat.attachments.isEmpty)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Choose files to send to \(target.speakerTitle)"
        if panel.runModal() == .OK { chat.attach(panel.urls) }
    }

    /// What is on the pasteboard, if it is files or a picture and not words: a picture
    /// copied from a page or a screenshot, or files copied in the Finder.
    /// The key that pastes: whichever one types "v" as the keyboard is set. Where it is
    /// set to letters that are not these, the key in V's place, as the system has it.
    private static func isV(_ event: NSEvent) -> Bool {
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if typed == "v" { return true }
        return event.keyCode == 9 && !typed.isEmpty && !typed.unicodeScalars.allSatisfy(\.isASCII)
    }

    private func pasteAttachments() -> Bool {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            chat.attach(urls)
            return true
        }
        // Words copied with a picture of them, as from a document, are pasted as words.
        guard board.string(forType: .string) == nil else { return false }
        // Handed on as it is: making a PNG of it is done off the main thread.
        if let picture = board.data(forType: .png) ?? board.data(forType: .tiff) {
            chat.attach(picture: picture)
            return true
        }
        return false
    }

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 0) {
        if let bot = target.bot, let reference = chat.draftReference(for: target) {
            HStack(spacing: 6) {
                Image(systemName: reference.request.symbol)
                Text(verbatim: reference.request.title(for: bot, in: roster)).lineLimit(1)
                Button {
                    chat.draft = reference.request.removingTeam(from: reference.body)
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .disabled(isCovered)
                .help(reference.request.clearLabel)
                .accessibilityLabel(reference.request.clearLabel)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(theme.secondaryText)
            .padding(.leading, chat.cannotAttach ? 0 : 38)
            .padding(.top, 12)
            .task(id: reference.request) {
                // Undo can restore a phone request before Details has loaded here.
                guard case .routine = reference.request, roster.routineTitles[bot.id] == nil else { return }
                _ = await roster.routines(of: bot)
            }
        }
        if !chat.attachments.isEmpty || chat.attachProblem != nil {
            VStack(alignment: .leading, spacing: 6) {
                if !chat.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(chat.attachments) { file in
                                PickedChip(file: file) { chat.removeAttachment(file.id) }
                            }
                        }
                    }
                }
                if let problem = chat.attachProblem {
                    Text(problem)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .padding(.top, 12)
            .padding(.horizontal, 6)
        }
        HStack(alignment: .bottom, spacing: 8) {
            if !chat.cannotAttach {
                WhenHovered { isHovered in
                    Button(action: pick) {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                            .frame(width: 30, height: 30)
                            // A fill that shows on the box in both appearances.
                            .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                            .background(theme.hover, in: Circle())
                            .contentShape(Circle())
                            // Not on offer while the bot is answering, and seen not to be.
                            .opacity(chat.canAttach ? 1 : 0.4)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!chat.canAttach || isCovered)
                .help("Attach files")
                .accessibilityLabel("Attach files")
                .padding(.bottom, 8)
            }
            TextField(placeholder, text: chat.draftText(for: target), axis: .vertical)
                .textFieldStyle(.plain)
                // Under a panel the field takes no keys, however focus might reach it.
                .disabled(isCovered || clarifyAnswering)
                .font(.system(size: 14))
                .foregroundStyle(theme.text)
                .lineLimit(1...8)
                .focused($isFocused)
                .padding(.vertical, 14)
                // Return sends; Shift-Return and Option-Return start a new line. With the slash
                // menu open, Return chooses from it.
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers == .shift {
                        // A new line where the caret is, as Option-Return gives.
                        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                    } else if press.modifiers.isEmpty {
                        // With clarifying questions open, what is typed answers them.
                        if clarifying != nil {
                            if !clarifyAnswering { answerClarifying() }
                        } else if let menu, let lit = lit(in: menu) {
                            choose(lit)
                        } else if let bot = litMention {
                            // With the menu of bots up, Return names the lit one.
                            chooseMention(bot)
                        } else {
                            chat.submit(to: target, through: roster)
                        }
                    } else {
                        return .ignored
                    }
                    return .handled
                }
                // Escape puts the clarifying questions aside unanswered, as Cancel does.
                .onKeyPress(.escape, phases: .down) { _ in
                    guard let asked = clarifying else { return .ignored }
                    if asked.state == .open { chat.questions.answer(asked.instance, with: .skipped, for: target) }
                    return .handled
                }
                // A choice of the question showing is picked by its number, while nothing is
                // typed: with words in the box, a number is a number.
                .onKeyPress(characters: .decimalDigits, phases: .down) { press in
                    guard let asked = clarifying, chat.draft.isEmpty, press.modifiers.isEmpty,
                          let digit = Int(press.characters), digit >= 1 else { return .ignored }
                    // A number that picks nothing is typed as a number.
                    return chat.questions.toggle(digit - 1, in: asked.instance) ? .handled : .ignored
                }
                // The slash menu's keys, only while it is open: otherwise they are the box's.
                .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                    guard let menu else { return Self.isPlain(press) ? moveInMentions(1) : .ignored }
                    moveInMenu(1, menu)
                    return .handled
                }
                .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                    guard let menu else { return Self.isPlain(press) ? moveInMentions(-1) : .ignored }
                    moveInMenu(-1, menu)
                    return .handled
                }
                .onKeyPress(.tab, phases: .down) { press in
                    // Tab puts the name in the box, to type after.
                    guard let menu, let lit = lit(in: menu) else {
                        guard Self.isPlain(press), let bot = litMention else { return .ignored }
                        chooseMention(bot)
                        return .handled
                    }
                    litCommand = nil
                    chat.draft = "/\(lit.name) "
                    return .handled
                }
                .onKeyPress(.escape) {
                    // Closes the menu and leaves what was typed.
                    guard menu != nil else {
                        guard !mentions.isEmpty else { return .ignored }
                        mentionClosedAt = chat.draft
                        return .handled
                    }
                    menuClosedAt = chat.draft
                    return .handled
                }
            // With words typed the button sends them, even mid-answer; otherwise it stops the bot.
            if clarifyAnswering, chat.canStop {
                // The answer is on its way: the bot can still be stopped.
                button("stop.fill", "Stop", size: 10, theme) { chat.stop(target) }
            } else if clarifying != nil {
                button("arrow.up", "Answer", size: 14, theme) { answerClarifying() }
                    // Nothing to answer with yet: seen not to do anything, and does nothing.
                    .opacity(chat.questions.canAnswerShowing(with: chat.draft) ? 1 : 0.35)
                    .disabled(!chat.questions.canAnswerShowing(with: chat.draft) || isCovered)
            } else if canSend {
                // With the slash menu open it does what Return does: chooses.
                button("arrow.up", "Send message", size: 14, theme) {
                    if let menu, let lit = lit(in: menu) { choose(lit) } else { chat.submit(to: target, through: roster) }
                }
            } else if chat.canStop {
                button("stop.fill", "Stop", size: 10, theme) { chat.stop(target) }
            }
        }
        }
        .padding(.leading, chat.cannotAttach ? 18 : 8)
        .padding(.trailing, 8)
        .frame(minHeight: 46)
        .background(theme.composer, in: RoundedRectangle(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
        .frame(maxWidth: Self.width)
        // The slash menu floats above the box, from its leading edge.
        .overlay(alignment: .topLeading) {
            if let menu {
                SlashMenu(commands: menu, lit: lit(in: menu), scrollAsks: menuScrollAsks, isRegular: target.isRegular, choose: choose) { command in
                    // Only once the pointer has really moved since the menu opened.
                    guard NSEvent.mouseLocation != pointerAtOpen else { return }
                    pointerAtOpen = nil
                    litCommand = command.name
                }
                    .offset(y: -SlashMenu.height(for: menu) - 8)
            } else if !mentions.isEmpty {
                // The bots to name, in the same place and look, as in a group chat.
                let offered = mentions
                MentionMenu(
                    handles: offered.map { roster.handle(of: $0) }, lit: min(mentionChoice, offered.count - 1),
                    look: { handle in offered.first { roster.handle(of: $0) == handle }.map { roster.look(for: $0) } },
                    name: { handle in offered.first { roster.handle(of: $0) == handle }?.title ?? handle },
                    light: { mentionChoice = $0 }
                ) { handle in
                    if let bot = offered.first(where: { roster.handle(of: $0) == handle }) { chooseMention(bot) }
                }
                .frame(width: 360)
                .offset(y: -MentionMenu.height(rows: offered.count) - 8)
            }
        }
        // Typing goes back to the first command that answers, as in search.
        .onChange(of: chat.draft) {
            litCommand = nil
            mentionChoice = 0
            if chat.draft != mentionClosedAt { mentionClosedAt = nil }
            // Escape kept the menu closed for that text only, not whenever it comes again.
            if chat.draft != menuClosedAt { menuClosedAt = nil }
            menuScrollAsks += 1
        }
        .onChange(of: menu != nil) { _, open in pointerAtOpen = open ? NSEvent.mouseLocation : nil }
        // Where the caret is, from the box's own editor, which says when it moves.
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            // Not asked of the box's focus as SwiftUI has it, which can come a moment after
            // the editor says where its caret is.
            guard let editor = note.object as? NSTextView, editor === NSApp.keyWindow?.firstResponder else { return }
            let range = editor.selectedRange()
            let atEnd = range.length == 0 && range.location == (editor.string as NSString).length
            if atEnd != caretAtEnd { caretAtEnd = atEnd }
        }
        .onChange(of: isFocused) { if !isFocused { caretAtEnd = true } }
        .task { await roster.readCommands() }
        .onAppear {
            isFocused = true
            // For screenshots in development: HERMES_BOT_DRAFT puts words in the box.
            if let words = ProcessInfo.processInfo.environment["HERMES_BOT_DRAFT"], chat.draft.isEmpty {
                chat.draft = words
                // HERMES_BOT_SEND=1 then sends it, to show a bot at work.
                if ProcessInfo.processInfo.environment["HERMES_BOT_SEND"] == "1" {
                    Task { try? await Task.sleep(for: .seconds(1)); chat.submit(to: target, through: roster) }
                }
            }
        }
        .onChange(of: chat.focusAsks) { isFocused = true }
        // The box took nothing while the questions' answer went: the caret comes back after,
        // if it was here when the answer went and has not been taken somewhere else since.
        .onChange(of: clarifyAnswering) { _, now in
            if now {
                caretWasHere = isFocused
            } else if caretWasHere, !isCovered, !(NSApp.keyWindow?.firstResponder is NSTextView) {
                isFocused = true
            }
        }
        // Paste, when what was copied is files or a picture: taken as attachments. Words
        // are left to the field as ever.
        // What the watcher goes by is kept where it can read it afresh each time: what
        // it was given when it was set up would be as things stood then.
        .onChange(of: isFocused, initial: true) { pasteGate.hasCaret = isFocused }
        .onChange(of: isCovered, initial: true) { pasteGate.isCovered = isCovered }
        .onAppear {
            if let pasteWatch { NSEvent.removeMonitor(pasteWatch) }
            let gate = pasteGate
            pasteWatch = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Only a paste into this message box: Command and V and nothing else (Caps
                // Lock aside, and whatever letters the keyboard is set to), in the main
                // window and no sheet or panel, with the caret in a text field, and this
                // chat's box the one that has it.
                let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
                guard gate.hasCaret, !gate.isCovered, held == .command,
                      Self.isV(event), chat.canAttach,
                      let window = event.window, window.isKeyWindow, window.canBecomeMain, window.attachedSheet == nil,
                      window.firstResponder is NSTextView
                else { return event }
                return pasteAttachments() ? nil : event
            }
        }
        .onDisappear {
            if let pasteWatch { NSEvent.removeMonitor(pasteWatch) }
            pasteWatch = nil
        }
    }

    private func button(_ symbol: String, _ label: String, size: CGFloat, _ theme: Theme, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: size, weight: .bold))
                    .foregroundStyle(theme.canvas)
                    .frame(width: 30, height: 30)
                    .background(theme.text.opacity(isHovered ? 0.82 : 1), in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
        .padding(.bottom, 8)
    }
}

extension EnvironmentValues {
    /// A panel is open over the window, so what is behind it takes no input.
    @Entry var isCovered = false
    /// How wide the bot's name is where it floats over the chat.
    @Entry var pillWidth: CGFloat = 160
    /// The part of the chat nothing floats over, top to bottom in `ChatView.pane`. Nil
    /// outside a chat, where a page sends nothing.
    @Entry var chatClear: ClosedRange<CGFloat>? = nil
}

/// Collects what was dropped, as each file's address arrives from wherever it came.
private final class Dropped: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [URL] = []
    var urls: [URL] { lock.withLock { found } }
    func add(_ url: URL) { lock.withLock { found.append(url) } }
}

/// What the paste watcher goes by, read afresh at each key press.
@MainActor
private final class PasteGate {
    var hasCaret = false
    var isCovered = false
}
